---
tags: [windows, setup, install, wsl2, build]
languages: [powershell]
since: 2024-01-01
last_verified: 2026-12-20
sources:
  - https://learn.microsoft.com/en-us/windows/wsl/install
  - https://learn.microsoft.com/en-us/windows/wsl/basic-commands
authority: high
status: current
---

# Windows Setup Cheatsheet

@trace spec:windows-native-tray, spec:wsl-runtime

**Use when**: installing, locating, repairing or building Tillandsias on Windows.

Tillandsias on Windows is a native tray app plus its own WSL2 distro, named `tillandsias`. Podman runs inside that distro. There is no Podman for Windows to install, and `podman machine` is not used.

## Install

```powershell
irm https://github.com/8007342/tillandsias/releases/latest/download/install-windows.ps1 | iex
```

The installer needs no administrator rights for its own files. It checks the download's SHA-256, installs the tray, adds a Start Menu shortcut and starts the tray, which then sets up the distro. If WSL is missing it runs `wsl --install --no-distribution`, which needs a Windows restart afterwards.

Every run also does a soft reset and sets the guest up again, so running it twice is the repair for a broken install. The reset keeps the distro, the Vault store, the sign-ins and the downloads. It wipes derived state inside the guest and restarts the guest's daemon, so do not run it while a forge is working.

| Need | How |
|------|-----|
| A given version | Set `$env:TILLANDSIAS_VERSION` before the command |
| The daily build | Set `$env:TILLANDSIAS_CHANNEL='unstable'` before the command |
| Remove the app, keep the distro | `install-windows.ps1 -Uninstall` from the install folder |
| Remove everything | `install-windows.ps1 -Purge`. This unregisters the distro, and its data is lost |

Requirements: Windows 11, or Windows 10 version 2004 (build 19041) or later, for `wsl --install`.

## Where things are

| Item | Path |
|------|------|
| App and installer copy | `%LOCALAPPDATA%\Programs\Tillandsias\` |
| Tray | `%LOCALAPPDATA%\Programs\Tillandsias\tillandsias-tray.exe` |
| Start Menu shortcut | `%APPDATA%\Microsoft\Windows\Start Menu\Programs\Tillandsias.lnk` |
| Distro disk | `%LOCALAPPDATA%\tillandsias\wsl\` |
| Tray log | `%LOCALAPPDATA%\tillandsias\logs\tray.log` |
| One-tray-at-a-time lock | `%LOCALAPPDATA%\tillandsias\tray-windows.lock` |
| Install log | `%TEMP%\tillandsias-install.log` |
| Reset and setup log of the last install | `%TEMP%\tillandsias-setup.log` |

## Look, without changing anything

```powershell
& "$env:LOCALAPPDATA\Programs\Tillandsias\tillandsias-tray.exe" --diagnose
& "$env:LOCALAPPDATA\Programs\Tillandsias\tillandsias-tray.exe" --logs --tail 50
wsl -l -v
wsl -d tillandsias --exec podman ps --all
```

| If you see | Then |
|---|---|
| No `tillandsias` in `wsl -l -v` | The tray has not set the distro up yet. Start the tray |
| `podman` is not recognized in PowerShell | Expected. Go through `wsl -d tillandsias --exec podman ...` |
| "Tray is already running" | One tray is open already. Use that one |
| The distro stops answering after sleep | Quit the tray, run `wsl --terminate tillandsias`, start the tray |
| `wsl --install` finished but WSL does not work | Restart Windows, then start the tray |

`wsl --shutdown` stops every distro on the host, not only this one. For what each restart resets, see `docs/cheatsheets/runtime/wsl/architecture-isolation.md`.

## Build the tray

```powershell
scripts\build-windows-tray.ps1
```

The full steps, including the guest binary that has to be staged first, are in `skills/build-windows-tray/SKILL.md`. Without that binary the build still succeeds, but the tray carries an empty guest.

| Tool | Install | Purpose |
|------|---------|---------|
| Rust | `winget install Rustlang.Rustup` | Compiler |
| VS Build Tools | `winget install Microsoft.VisualStudio.2022.BuildTools` | MSVC linker, Windows SDK |

## Provenance

- https://learn.microsoft.com/en-us/windows/wsl/install: the Windows versions `wsl --install` needs, and the restart after it. Fetched 2026-12-20.
- https://learn.microsoft.com/en-us/windows/wsl/basic-commands: `--no-distribution`, `--terminate`, `--shutdown`, and that `--unregister` loses all data in the distro. Fetched 2026-12-20.
- `scripts/install-windows.ps1`: download, channels, paths, the soft reset, uninstall and purge.
- Paths, networks and read-only commands were checked on an installed Windows 11 host on 2026-12-20. Install, reset, uninstall and purge were read from the script, not run.
- The two `winget` package names were carried over from the previous version and not checked again.
- **Last updated:** 2026-12-20
