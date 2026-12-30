---
tags: [windows, build, dev, cross-platform]
languages: [powershell, rust]
since: 2026-04-26
last_verified: 2026-12-20
sources:
  - scripts/build-windows-tray.ps1
  - skills/build-windows-tray/SKILL.md
  - https://learn.microsoft.com/en-us/windows/wsl/install
authority: high
status: current
tier: bundled
summary_generated_by: hand-curated
bundled_into_image: true
committed_for_project: false
---

# Windows native dev build

@trace spec:windows-native-tray
@cheatsheet runtime/windows-tray-dev.md

**Use when**: building Tillandsias from source on a Windows host and you need to know where to start.

Windows builds one native program: the tray, `tillandsias-tray.exe`. Everything else is Linux code that runs inside the `tillandsias` WSL2 distro. No Podman for Windows is needed, and `podman machine` is not used.

## Build

```powershell
$env:Path = "$env:USERPROFILE\.cargo\bin;$env:Path"
scripts\build-windows-tray.ps1
```

The result is `target\release\tillandsias-windows-tray.exe`. It is installed as `tillandsias-tray.exe`.

The tray carries the Linux guest program inside it. Put a real one in place before a build you mean to install: the script refuses to package an empty one, but plain `cargo build` only warns. Steps: `skills/build-windows-tray/SKILL.md`.

## Where the rest is

| You need | Read |
|---|---|
| Toolchain, tests, lint, known Win32 traps | `cheatsheets/runtime/windows-tray-dev.md` |
| Every step from sync to installed and checked | `skills/build-windows-tray/SKILL.md` |
| Install for a user, paths, look at an install | `docs/cheatsheets/windows-setup.md` |
| How the distro is made and started | `cheatsheets/runtime/wsl2-provisioning.md` |
| What `--diagnose` reports | `cheatsheets/runtime/windows-tray-diagnostics.md` |

## Common pitfalls

| Symptom | Cause | Fix |
|---|---|---|
| Warning: the guest asset `is 0 bytes (placeholder)` | No guest program was staged | Stage one, then build again |
| A Linux build cannot find `images/router/tillandsias-router-sidecar` | It is a build result and is never committed | Run `scripts/build-sidecar.sh` |

## Provenance

- `scripts/build-windows-tray.ps1`, `skills/build-windows-tray/SKILL.md` and `crates/tillandsias-windows-tray/build.rs`, read 2026-12-20.
- <https://learn.microsoft.com/en-us/windows/wsl/install>: WSL needs Windows 11, or Windows 10 version 2004 and later. Fetched 2026-12-20.
- **Last updated**: 2026-12-20. Before this, the sheet described a build through scripts that are no longer in the repo.
