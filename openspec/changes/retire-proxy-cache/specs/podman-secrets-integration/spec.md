## MODIFIED Requirements

### Requirement: Secrets mounted via `--secret` flag, never bind mounts
<!-- req-id: 54790a9e -->

All credential material MUST be mounted into containers using podman's `--secret`
flag, which places secrets at `/run/secrets/<name>` inside the container (tmpfs,
read-only, inaccessible to `podman inspect`). Bind mounts for credentials are
MUST_NOT be used.

@trace spec:podman-secrets-integration

#### Scenario: Proxy container receives no CA material
- **WHEN** the proxy container is launched
- **THEN** the launcher MUST NOT bind the runtime secret file
  `tillandsias-ca-key`, the CA certificate, or any other CA material into it,
  and MUST NOT pass a CA `--secret` (order 2609-gt7x: Squid bumps nothing and
  mints no certificates)
- **AND** the proxy entrypoint MUST start without `/run/secrets/tillandsias-ca-key`
- **AND** the CA private key MUST NOT be bound into any container from a
  durable path: no `intermediate.key` bind from the CA directory, the state dir
  or the cache dir

#### Scenario: Vault container receives unseal key
- **WHEN** the vault container is launched
- **THEN** the tray MUST add `--secret=tillandsias-vault-unseal` to the `podman run` command
- **AND** the vault entrypoint MUST read the unseal key from `/run/secrets/vault-unseal`
- **AND** the unseal key SHALL NOT appear in environment variables or bind mounts.

#### Scenario: Git service container receives Vault Agent AppRole material
- **WHEN** the git service container is launched and Vault is running
- **THEN** the tray MUST add
  `--secret=tillandsias-vault-approle-git-mirror-agent-<id>-<issuance>,target=vault-approle,uid=1000,gid=1000,mode=0400`
- **AND** the container bootstrap MUST read the document from
  `/run/secrets/vault-approle`
- **AND** Vault Agent MUST write its client token only to
  `/tmp/tillandsias-vault-token`
- **AND** the container MUST receive `VAULT_ADDR=https://vault:8200` and
  `VAULT_ROLE=git-mirror-agent`
- **AND** the container MUST NOT receive AppRole or token values via
  environment variables, command arguments, or bind mounts

#### Scenario: Configured OpenCode receives a provider-scoped AppRole token
- **WHEN** a Gemini API key exists in Vault and an OpenCode or OpenCode Web
  forge is launched
- **THEN** the tray MUST bind exactly one runtime secret file,
  `tillandsias-vault-token-opencode-forge-<id>`, read-only at
  `/run/secrets/vault-token` with the scoped vault-token options
  (`GIT_VAULT_TOKEN_SECRET_OPTS`), gated on a configured provider, and no
  second token
- **AND** the container MUST receive `VAULT_ROLE=opencode-forge`
- **AND** the Gemini key and derived `OPENCODE_AUTH_CONTENT` document MUST NOT
  appear in Podman argv or launcher logs
- **AND** the entrypoint MAY export the derived document only inside the
  OpenCode process environment after reading Vault.

#### Scenario: Provider-free forge containers receive no credential mount
- **WHEN** a maintenance forge or an OpenCode forge without a configured
  Gemini key is launched
- **THEN** the tray MUST NOT add any provider token mount (runtime secret
  file or `--secret`)
- **AND** the forge container MUST have zero provider credential mounts
- **AND** an accountability log entry MUST record
  `credential-free (no token mounts)`, `spec="podman-secrets-integration"`

#### Scenario: Terminal containers receive no credentials
- **WHEN** a terminal or root terminal container is launched
- **THEN** the tray MUST NOT add any `--secret` flags for credentials
- **AND** the terminal container MUST have zero credential mounts
