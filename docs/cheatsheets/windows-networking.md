---
tags: [windows, macos, networking, enclave, podman, wsl2]
languages: [powershell]
since: 2024-01-01
last_verified: 2026-12-20
sources:
  - https://learn.microsoft.com/en-us/windows/wsl/about
authority: high
status: current
---

# Windows/macOS Enclave Networking

@trace spec:enclave-network, spec:wsl-runtime

**Use when**: a container on a Windows host cannot reach another one, or you need to know how the enclave network differs from Linux.

It does not differ. Podman runs inside a Linux guest: the `tillandsias` WSL2 distro on Windows, a VM on macOS. The guest creates the same networks as a Linux host, and containers find each other by the same names. `podman machine` is not used, and no port mapping stands in for the enclave.

| Network | Internal | Who is on it |
|---|---|---|
| `tillandsias-enclave` | yes, no way out | every Tillandsias container |
| `tillandsias-egress` | no | the proxy, which is on both |

Containers reach services by alias, for example `http://proxy:3128`, and not through `localhost`. The list of members is in `openspec/specs/enclave-network/spec.md`.

## Check it on Windows

These commands only read:

```powershell
wsl -d tillandsias --exec podman network ls
wsl -d tillandsias --exec podman network inspect tillandsias-enclave
wsl -d tillandsias --exec podman ps --format "{{.Names}} {{.Networks}} {{.Ports}}"
```

| If you see | Then |
|---|---|
| `tillandsias-enclave` is missing | No container has been launched yet. The network is made at the first launch |
| `"internal": false` on `tillandsias-enclave` | Containers could get out directly. Report it; do not work around it |
| A service has no address on `127.0.0.1` | Expected. Only the router publishes a port to the host |

## What Windows does share

All WSL2 distros on a host share one network namespace. So a port the router publishes on `127.0.0.1` in this distro is also taken for the user's other distros. See `docs/cheatsheets/runtime/wsl/architecture-isolation.md`.

## Provenance

- `openspec/specs/enclave-network/spec.md`: the network, its members, and the proxy on two networks.
- `crates/tillandsias-vm-layer/src/vz.rs`: podman is installed inside the macOS guest. Read, not checked on a Mac.
- Checked on an installed Windows 11 host on 2026-12-20: both networks and their `internal` setting, the proxy on both, vault and router on the enclave only, and the router's port on `127.0.0.1`.
- https://learn.microsoft.com/en-us/windows/wsl/about: WSL 2 distros share one network namespace. Fetched 2026-12-20.
- **Last updated:** 2026-12-20
