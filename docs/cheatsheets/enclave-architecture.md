---
tags: [enclave, podman, networking, containers, security]
languages: []
since: 2024-01-01
last_verified: 2026-04-27
sources:
  - https://docs.podman.io/en/stable/markdown/podman-network-create.1.html
authority: high
status: current
---

# Enclave Architecture

## Overview

Tillandsias isolates development environments using a 4-container enclave behind an internal podman network. The forge container (where the user works) has ZERO direct internet access and ZERO credentials. All external traffic flows through an allowlisting proxy (it cached until 2026-12-05; the cache and its TLS interception were retired by order 2609-gt7x). Credentials are held by a dedicated git service that communicates with the host keyring via D-Bus. An inference container provides local AI model access without external network.

@trace spec:enclave-network, spec:proxy-container

## Architecture Diagram

```
                          ┌─────────────────────────────────────────────────┐
                          │           tillandsias-enclave (--internal)      │
                          │                                                 │
  ┌──────────┐            │  ┌──────────┐    ┌──────────┐   ┌───────────┐  │
  │          │◄──bridge───┤  │  proxy   │    │   git    │   │ inference │  │
  │ internet │            │  │  :3128   │    │ service  │   │  (ollama) │  │
  │          ├──bridge───►│  │  squid   │    │  mirror  │   │           │  │
  └──────────┘            │  └────▲─────┘    └────▲─────┘   └─────▲─────┘  │
                          │       │               │               │        │
                          │       │ HTTP_PROXY    │ git://        │ :11434 │
                          │       │               │               │        │
                          │  ┌────┴───────────────┴───────────────┴─────┐  │
                          │  │                forge                     │  │
                          │  │     user workspace + AI agent           │  │
                          │  │     NO credentials, NO external net     │  │
                          │  └─────────────────────────────────────────┘  │
                          │                                                 │
                          └─────────────────────────────────────────────────┘
                                        ▲
                                        │ D-Bus (git service only)
                                        ▼
                               ┌─────────────────┐
                               │   host keyring   │
                               │  (GNOME/KDE/     │
                               │   macOS/Windows) │
                               └─────────────────┘
```

**Key invariant**: Only the proxy container is dual-homed (enclave + bridge). Every other container is enclave-only. The forge has no route to the internet except through the proxy, and no credentials at all.

@trace spec:enclave-network

## Container Types

| Container | Image | Network | Credentials | Lifecycle | Purpose |
|-----------|-------|---------|-------------|-----------|---------|
| **proxy** | `tillandsias-proxy:v{VER}` (~15MB, Alpine + squid) | enclave + bridge (dual-homed) | None | Tray-session-scoped (started on first attach, stopped on tray exit) | HTTP/HTTPS forward proxy, domain allowlist, egress firewall (no cache, no TLS interception) |
| **git** | `tillandsias-git:v{VER}` | enclave only | `--secret=tillandsias-github-token` mounted at `/run/secrets/tillandsias-github-token` | Tray-session + per-project (one per project, persists across forge stops within a tray session) | Git mirror, credential-isolated push/pull |
| **forge** | `tillandsias-forge:v{VER}` | enclave only | **None** | Per-project, user-initiated (each "Attach Here" click) | Development environment, AI agent workspace |
| **inference** | `tillandsias-inference:v{VER}` | enclave only | None | Tray-session-scoped; started asynchronously off the critical path | Local AI model serving via ollama |

**Lifetime model:**

- **Tray mode**: `proxy` / `inference` are shared singletons for the tray-app's lifetime. `tillandsias-git-<project>` is project-scoped within a tray session and starts on the first attach for that project; it stops when the last forge for that project exits, matching `spec:git-mirror-service`. All services are torn down on tray exit via `EnclaveCleanupGuard`.
- **CLI mode** (`tillandsias --attach`): one-shot. `EnclaveCleanupGuard` stops proxy / inference / git-service and removes the enclave network on process exit (clean, panic, or Ctrl-C).
- **Crash recovery**: `TerminateProcess` / SIGKILL bypass Drop. Next tray startup runs `handlers::sweep_orphan_containers()` + `secrets::cleanup_all_token_files()` to reap anything left behind.

All containers: `--cap-drop=ALL`, `--security-opt=no-new-privileges`, `--userns=keep-id`, `--security-opt=label=disable`. A launch that lacks a required flag is refused.

Source: `validate_launch_argv` in `crates/tillandsias-podman/src/policy.rs`, and the `build_*_run_args` functions in `crates/tillandsias-headless/src/main.rs`
@trace spec:podman-orchestration, spec:enclave-network

## Phased Rollout

| Phase | What ships | Forge network | Forge credentials | Status |
|-------|-----------|---------------|-------------------|--------|
| **Phase 1** | Proxy + enclave network | Enclave + bridge (transitional) | Still has token mounts | COMPLETE |
| **Phase 2** | Git mirror service | Enclave + bridge (transitional) | Still has token mounts | COMPLETE |
| **Phase 3** | Credential isolation + mirror-only clone | Enclave only | ZERO — git service handles all auth | COMPLETE |
| **Phase 4** | Inference container | Enclave only | ZERO | Planned |

Phases 1-3 are complete. Phase 3 is the security milestone where forge loses both direct internet and credentials. Forge containers clone from the git mirror at startup (no fallback to direct mount) and push back via the enclave network. GitHub Login now runs inside the git service container instead of a standalone forge.

@trace spec:enclave-network, spec:proxy-container

## IPC Model

### Fast paths (direct enclave network)

These use the internal `tillandsias-enclave` network. No host mediation, low latency.

| Path | Protocol | From | To | Port | Purpose |
|------|----------|------|----|------|---------|
| Package install | HTTP/HTTPS via CONNECT | forge | proxy | 3128 | npm, pip, cargo, apt — cached |
| Git clone/fetch | git:// | forge | git service | 9418 | Local mirror, no credentials needed |
| AI inference | HTTP | forge | inference | 11434 | ollama API for local models |
| DNS (internal) | podman DNS | all containers | podman | — | Hostnames: `proxy`, `git-service`, `inference` |

### Audited paths (host-mediated)

These cross the enclave boundary.

| Path | Mechanism | From | To | Purpose |
|------|-----------|------|----|---------|
| Remote push/pull | D-Bus | git service | host keyring | Credential retrieval for authenticated git ops |
| Secret injection | D-Bus | git service | host keyring | Token read from OS keyring |
| Model downloads | HTTP via proxy | inference | proxy -> internet | Pulling ollama models through allowlist |
| Proxy egress | HTTP/HTTPS | proxy | internet | All outbound traffic (allowlist enforced) |

@trace spec:enclave-network, spec:proxy-container

## Domain Allowlist

The proxy enforces a curated domain allowlist via squid ACLs. Requests to unlisted domains are denied with a clear error. The allowlist is built into the proxy image and is not user-configurable in Phase 1.

Reference: `images/proxy/allowlist.txt`

| Category | Example domains | Why allowed |
|----------|----------------|-------------|
| Package registries | `registry.npmjs.org`, `crates.io`, `pypi.org`, `rubygems.org` | Package installation |
| CDNs | `cdn.jsdelivr.net`, `unpkg.com`, `cdnjs.cloudflare.com` | Frontend dependencies |
| Cloud SDKs | `*.amazonaws.com`, `*.googleapis.com`, `*.azure.com` | Cloud development |
| VCS | `github.com`, `gitlab.com`, `bitbucket.org` | Source code fetch (read-only via proxy) |
| Docs | `docs.rs`, `doc.rust-lang.org`, `developer.mozilla.org` | Documentation access |
| AI/ML | `ollama.com`, `huggingface.co`, `*.openai.com`, `api.anthropic.com` | Model downloads, API access |
| Security | `nvd.nist.gov`, `osv.dev`, `cve.org` | Vulnerability databases |

Power users can inspect denies and request additions. Per-project allowlist customization is planned for a future settings page.

@trace spec:proxy-container

## Look at a Running Enclave

Run these where podman runs. On Windows, put `wsl -d tillandsias --exec` in front.

```bash
podman ps --filter name=tillandsias-
podman network inspect tillandsias-enclave
podman logs tillandsias-proxy
```

The `--log-*` flags this sheet used to list went with the first tray.

## Security Model

### Defense in depth

| Layer | Mechanism | What it prevents |
|-------|-----------|------------------|
| **Network isolation** | `podman network create --internal` | Forge cannot reach internet directly |
| **Egress firewall** | Squid domain allowlist | Proxy blocks unlisted domains |
| **Credential isolation** | D-Bus to host keyring (git service only) | Tokens never enter forge containers (Phase 3+) |
| **Capability drop** | `--cap-drop=ALL` on every container | No privilege escalation |
| **No new privileges** | `--security-opt=no-new-privileges` | No setuid/setgid exploitation |
| **User namespace** | `--userns=keep-id` | Container user matches host user (no root) |
| **Ephemeral containers** | `--rm` on every container | No persistent state leakage |
| **Agent isolation** | Container mount topology | Sensitive dirs not mounted into forge |

### Per-container security posture

| Container | External network | Credentials | Attack surface |
|-----------|-----------------|-------------|----------------|
| **forge** | ZERO (enclave only, Phase 3+) | ZERO (Phase 3+) | Largest — runs user code and AI agents |
| **proxy** | Yes (dual-homed, allowlist only) | None | Medium — squid attack surface, but no credentials |
| **git** | ZERO (enclave only) | D-Bus to host keyring | Small — only handles git protocol |
| **inference** | ZERO (enclave only) | None | Small — ollama API, local models only |

### Threat model summary

The enclave architecture addresses three primary threats:

1. **AI agent exfiltration** — An agent inside forge cannot reach the internet directly. The proxy allowlist blocks unknown domains. Even if an agent crafts an HTTP request, it can only reach allowlisted package registries and docs sites.

2. **Credential theft** — In Phase 3+, forge containers have ZERO credentials. The git service holds tokens but has no external network access. An attacker must compromise both the git service AND the proxy to exfiltrate a token — and the proxy only allows specific domains.

3. **Supply chain poisoning** — The proxy does not cache or inspect packages (retired 2026-12-05, order 2609-gt7x); it only limits which registries can be reached. Package integrity is verified by the package managers (npm, cargo, pip) via their own checksums, over TLS that runs end to end to the registry.

**What is NOT protected:**
- If the host is compromised, the attacker has access to everything (keyring, D-Bus, podman socket).
- The proxy allowlist is generous by design — a determined attacker could encode data in DNS queries or HTTP headers to an allowed domain.
- Phase 1-2 are transitional: forge still has direct network and/or credentials until Phase 3.

@trace spec:enclave-network, spec:proxy-container

## Related

**Specs:**
- `openspec/changes/enclave-proxy-network/` — Phase 1 design, specs, and tasks
- `openspec/changes/enclave-proxy-network/specs/enclave-network/spec.md` — Network isolation requirements
- `openspec/changes/enclave-proxy-network/specs/podman-orchestration/spec.md` — Container security flags

**Source files:**
- `crates/tillandsias-headless/src/main.rs` — `ensure_enclave_for_project`, `ensure_enclave_network`, `ensure_proxy_running`
- `crates/tillandsias-core/src/container_profile.rs` — Proxy and forge profiles
- `crates/tillandsias-podman/` — Network create/inspect/remove

**Cheatsheets:**
- `docs/cheatsheets/secrets-management.md` — Token lifecycle and credential delivery
- `docs/cheatsheets/token-rotation.md` — Fine-grained PAT refresh schedule
- `docs/cheatsheets/logging-levels.md` — Full logging system reference

## Provenance

- https://docs.podman.io/en/stable/markdown/podman-network-create.1.html — podman network create flags including `--internal` (disables IP forwarding, aardvark-dns resolves container names only, no default route added to containers)
- **Last updated:** 2026-04-27
