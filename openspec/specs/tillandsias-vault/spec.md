<!-- @trace spec:tillandsias-vault -->
# tillandsias-vault Specification

## Status

active
phase: 6.6

## Purpose

Run a HashiCorp Vault container as the default and ONLY Linux secrets backend for
Tillandsias. Vault stores long-lived external credentials, starting with the
GitHub token at `secret/github/token`, and issues short-lived per-container
tokens scoped by fine-grained ACL policies.

Phase 6.5 hardens the Vault integration by removing the legacy keyring fallback,
mandating the use of the host OS native keychain for auto-unseal key storage across
all platforms (including Linux), and requiring a true `vault operator rekey` to
eliminate the transitional XOR envelope.

Cross-references:
- `host-shell-architecture` - host process owns platform bootstrap and keychain delivery.
- `vm-provisioning-lifecycle` - first-run Vault image/container provisioning.
- `vsock-transport` - Windows/macOS host shells deliver host state to the VM.
- `git-mirror-service` - consumes `git-mirror-policy` AppRole tokens for GitHub push.

## Requirements

### Requirement: Vault container runs inside the secrets boundary with persistent storage
<!-- req-id: 48a0c6fb -->
- **ID**: tillandsias-vault.deployment.vault-container@v3
- **Modality**: MUST
- **Measurable**: true
- **Invariants**: [tillandsias-vault.invariant.vault-listener-boundary-scoped, tillandsias-vault.invariant.vault-storage-persistent]

The `tillandsias-vault` container SHALL run with hostname/network alias `vault`
and persistent storage at `/vault/data`, backed by a HOST DIRECTORY bind mount
(`file` storage backend) that lives OUTSIDE anything a SOFT reset destroys.
On native Linux that directory is `~/.tillandsias/vault/data`
(`TILLANDSIAS_HOME/vault/data`; the legacy `<cache>/vault-data` is migrated
there once, `host-state-lifecycle`), mounted `.../vault/data:/vault/data:U`.
In the macOS and Windows guest regimes the directory is
`/root/.tillandsias/vault/data` INSIDE the guest: a SOFT reset keeps the guest
and therefore the store; a HARD reset (`--reset-guest`) destroys the guest
and the store with it and clears the share, and says so first. AMENDED
2026-09-27 (1438-pk9j): the 1437-8c6p text required a host-persistent store
for guest regimes; the operator's SOFT/HARD ruling makes the guest itself the
persistent thing, so an evacuate-or-share mechanism is no longer required
for the Vault store. CORRECTED 2026-09-27 (order 1437-8c6p): this requirement previously
named a podman NAMED VOLUME `tillandsias-vault-data`; no such volume has ever
existed in the launcher (`launch_vault_container` binds the directory), and
the wrong name cost the store its survival analysis — a named volume dies in
`podman system reset`, a host directory does not. Vault SHALL listen on `0.0.0.0:8200` inside its
container/network namespace using a leaf certificate signed by the enclave CA.
The leaf certificate SHALL cover `vault`, `localhost`, and `127.0.0.1`, and its
private key SHALL enter the container only through a Podman secret. An in-VM
headless launcher SHALL use `https://vault:8200` and SHALL NOT publish Vault to
the VM host namespace; provisioning SHALL own resolution of the `vault` alias.
The native rootless Linux compatibility path, which cannot resolve or route to
the Podman bridge alias, MAY publish `127.0.0.1:8201:8200` for its host-process
bootstrap client. No path may publish Vault on `0.0.0.0`, a non-loopback
address, or a remote interface. Windows and macOS hosts SHALL keep Vault
reachable through the VM/control channel rather than exposing it to the
external host network.

@trace spec:tillandsias-vault

#### Scenario: Default bootstrap starts Vault
- **WHEN** `tillandsias --init` runs
- **THEN** the launcher SHALL build or reuse the `tillandsias-vault` image
- **AND** the launcher SHALL start `tillandsias-vault` with the host directory
  bound at `/vault/data` (`~/.tillandsias/vault/data:/vault/data:U` on Linux)
- **AND** Vault SHALL be reachable by the in-VM headless and enclave peers at
  `https://vault:8200`
- **AND** the in-VM Vault launch SHALL have no host port mapping
- **AND** only the native rootless Linux compatibility launcher MAY map
  `127.0.0.1:8201:8200`
- **AND** host and enclave clients SHALL verify Vault with the enclave CA
- **AND** Vault SHALL NOT be published on a non-loopback address.

#### Scenario: Vault data survives restart
- **WHEN** Tillandsias stops and starts again
- **THEN** secrets written before the stop SHALL be readable after restart
- **AND** the same host directory SHALL be mounted at `/vault/data`.

#### Scenario: Guest regimes keep the store through a SOFT reset
- **WHEN** the macOS or Windows tray runs `--reset-state` (SOFT,
  `host-state-lifecycle`)
- **THEN** the guest disk SHALL NOT be recreated and
  `/root/.tillandsias/vault/data` inside it SHALL keep its content digest
- **AND** the freshly created Vault container in the reset guest SHALL unseal
  with the host-delivered share and read the pre-reset secrets.
- Pre-fix result: FAILS on both platforms — today's `--reset-state` destroys
  the guest disk on both (`wipe_provisioned_artifacts`, `wsl --unregister`).

#### Scenario: A HARD reset takes the store and the share together
- **WHEN** the macOS or Windows tray runs `--reset-guest` (HARD)
- **THEN** the announcement SHALL say the store and its share are being
  removed
- **AND** after provisioning, Vault SHALL be freshly initialised and no stale
  share SHALL be delivered to the new guest (the 803-49re shape).

#### Scenario: Non-loopback exposure is forbidden
- **WHEN** container launch arguments are inspected
- **THEN** no `--publish` argument SHALL expose Vault as `0.0.0.0:8200`,
  `0.0.0.0:8201`, `<host-ip>:8200`, or `<host-ip>:8201`.

### Requirement: Auto-unseal key securely stored in host native keychain with versioning
<!-- req-id: a60a28de -->
- **ID**: tillandsias-vault.security.transparent-auto-unseal@v4
- **Modality**: MUST
- **Measurable**: true
- **Invariants**: [tillandsias-vault.invariant.no-passphrase-prompt-ever, tillandsias-vault.invariant.unseal-key-tmpfs-only, tillandsias-vault.invariant.ca-keys-tmpfs-links, tillandsias-vault.invariant.host-keychain-storage, tillandsias-vault.invariant.keychain-sanitization, tillandsias-vault.invariant.unseal-400-classified]

Vault SHALL auto-unseal on every boot with zero user interaction. The unseal key
(the single Shamir share generated by Vault during initialization) SHALL be stored directly
in the host OS's native secure keychain (Secret Service/KWallet on Linux, Credential
Manager on Windows, Keychain on macOS) under the versioned name `vault-shamir-share-v1`.
NOTE: Stock Vault cannot install a host-chosen Shamir share, so a literal `operator rekey` to a
pre-derived HKDF key is not supported; instead, the host launcher captures the random Vault-generated
share on first boot, persists it in the host keychain, and deletes all local on-disk copies. The
installation anchor HKDF key K may optionally be used as an encryption wrapper for the stored share.

The host MUST implement secret versioning (e.g., `vault-shamir-share-v1`).
On launch, the host SHALL sanitize and delete any stale, older-version keys or
keys associated with non-existent container instances to maintain a minimal
attack surface. The unseal key SHALL NOT be a podman secret: podman's file
driver, and every container's copy of a mounted secret, are plaintext on durable
disk. It SHALL instead be written for each launch to a 0444 file inside a 0700
directory on tmpfs (`$XDG_RUNTIME_DIR/tillandsias/vault-unseal/key`, refused
when that directory is not tmpfs), bind-mounted read-only at
`/run/secrets/tillandsias-vault-unseal`, and overwritten and removed as soon as
the launch settles. The key SHALL be read afresh on every launch from the OS
keyring on a host, or from the host's in-memory delivery in a guest (operator
ruling 2026-10-19, order 1118-fqfk: "Credentials lost is a better outcome than
unencrypted credentials").

The enclave CA key (`intermediate.key`), the preview CA key (`preview-ca.key`)
and the Vault TLS leaf key (`vault.key`) SHALL NOT rest on durable disk in the
clear either (1118-fqfk slice 2b). On a host whose runtime directory is tmpfs,
each key path SHALL be a symlink into the 0700 tmpfs directory
`$XDG_RUNTIME_DIR/tillandsias/keys`, and a mint SHALL write the key there, never
beside its certificate. A CA key's durable copy SHALL be an OS keyring entry
(`ca-key:<file name>`) sealed with the SHA-256 of the certificate it pairs
with; the leaf key has no durable copy. At launch, a plaintext key file SHALL be
deleted and never imported; a dangling link SHALL be refilled from the keyring
only when the entry was sealed against the certificate on disk; and any key
that cannot be refilled SHALL leave its CA to be minted again. A keyring that
does not take a copy SHALL NOT fail the launch: the key lives for that session.
Readers keep the key path, so containers receive the bytes as before (runtime
secrets copy the file's contents). VM guests are out of this paragraph's scope
until 1118 slice 3.

The transitional XOR envelope is FORBIDDEN. The launcher MUST capture the Vault-generated
Shamir share once during first-boot initialization, store it securely in the host native
keychain, and delete all persistent on-disk copies immediately. `init.json` and `init.envelope`
MUST be deleted immediately after initialization.

The entrypoint SHALL inspect the HTTP status of an unseal request without
`curl -f`. HTTP 400 SHALL be classified as a wrong key and SHALL emit the exact
marker `FATAL: unseal request returned HTTP 400: wrong key`. That marker on an
initialized store means the store is unopenable: the host SHALL wipe it once,
print the named `sign-in-again` line, and relaunch Vault afresh. It SHALL NOT
attempt a salvage (the retired one-shot recovery seam), and no other launch
failure SHALL wipe.

@trace spec:tillandsias-vault, spec:host-shell-architecture

#### Scenario: First boot unseals and captures share without prompt
- **WHEN** Vault is provisioned for the first time
- **THEN** Vault SHALL initialize and generate a Shamir unseal share
- **AND** the launcher SHALL capture this share, store it in the host OS keychain
- **AND** the launcher SHALL permanently delete all local on-disk copies of the share and `init.json`
- **AND** Vault SHALL transition to `sealed=false` without any terminal prompt.

#### Scenario: Subsequent boots unseal without prompt
- **WHEN** Tillandsias restarts
- **THEN** the launcher SHALL retrieve the live unseal key from the host OS keychain
- **AND** Vault SHALL unseal using this key
- **AND** the user SHALL see no credential or passphrase prompt.

#### Scenario: Subsequent boot presents the wrong key
- **WHEN** Vault returns HTTP 400 to the unseal request
- **THEN** the entrypoint SHALL emit
  `FATAL: unseal request returned HTTP 400: wrong key`
- **AND** the host recovery classifier SHALL treat the failure as a proven key
  rejection only when that marker is present.

#### Scenario: Unseal key never lands on persistent disk
- **WHEN** Vault is running
- **THEN** `/run/secrets/vault-unseal` SHALL be tmpfs-backed
- **AND** no persistent file under `/vault` or `/etc` SHALL contain the unseal
  key bytes in plaintext or XOR'd form.

#### Scenario: Stale keychain entries are sanitized
- **WHEN** the host launcher initializes
- **THEN** it SHALL scan the host OS keychain for `tillandsias-vault-unseal-*` and `vault-shamir-share-*`
- **AND** SHALL delete any entries that are not the current version (`v1`) or belong to defunct installations.

### Requirement: Vault is the ONLY secret store (Legacy Fallback Removed)
<!-- req-id: 3aff9d04 -->
- **ID**: tillandsias-vault.linux.only-secret-store@v3
- **Modality**: MUST
- **Measurable**: true
- **Invariants**: [tillandsias-vault.invariant.vault-always-on-linux, tillandsias-vault.invariant.legacy-flags-rejected]

Vault is the exclusive secrets backend. The legacy keyring-backed podman-secret flow
(`--legacy-keyring-secrets` and `--without-vault`) was removed in v0.3.
`tillandsias --init` SHALL ALWAYS bootstrap Vault. `tillandsias --github-login` SHALL
ALWAYS store the GitHub token in Vault at `secret/github/token`.

@trace spec:tillandsias-vault

#### Scenario: GitHub login writes to Vault
- **WHEN** the user runs `tillandsias --github-login`
- **THEN** the git container SHALL capture the GitHub token
- **AND** SHALL write it to Vault at `secret/github/token`
- **AND** SHALL read the token back and fail if the stored value does not match.
- **AND** the token SHALL NOT be extracted or stored on the host.

#### Scenario: Legacy flags are rejected
- **WHEN** `--legacy-keyring-secrets` or `--without-vault` is passed
- **THEN** the launcher SHALL exit with a fatal error indicating the flags are removed.

### Requirement: Policy taxonomy enforces least privilege per container kind
<!-- req-id: fb4a088f -->
- **ID**: tillandsias-vault.security.policy-taxonomy@v2
- **Modality**: MUST
- **Measurable**: true
- **Invariants**: [tillandsias-vault.invariant.policies-defined, tillandsias-vault.invariant.forge-policy-has-no-token-read, tillandsias-vault.invariant.opencode-forge-policy-scoped]

Vault SHALL be configured idempotently with these ACL policies:

- `git-mirror-policy` can read only `secret/data/github/token`.
- `forge-policy` can read only non-token forge material such as
  `secret/data/ca/proxy-cert`; it cannot read GitHub or future external-service
  tokens.
- `tray-policy` can create, read, update, delete, and list under `secret/*` for
  host-owned credential management and migrations.
- `inference-policy` remains empty until an inference credential contract exists.
- Provider login and forge policies are separate. In particular,
  `opencode-forge-policy` can read only the existing
  `secret/data/gemini/api-key` value; it cannot read metadata, create, update,
  delete, list, or read a sibling provider path.

@trace spec:tillandsias-vault

#### Scenario: forge-policy token cannot read GitHub token
- **WHEN** a token scoped to `forge-policy` calls `vault kv get secret/github/token`
- **THEN** Vault SHALL return HTTP 403 with `permission denied`
- **AND** the audit log SHALL record the denied path and policy.

#### Scenario: git-mirror-policy token can read its own token only
- **WHEN** a token scoped to `git-mirror-policy` reads `secret/github/token`
- **THEN** the call SHALL succeed
- **WHEN** the same token tries to read `secret/ca/proxy-cert`
- **THEN** the call SHALL return HTTP 403.

#### Scenario: tray-policy can rotate any secret
- **WHEN** a token scoped to `tray-policy` writes `secret/github/token` with a fresh value
- **THEN** the call SHALL succeed
- **AND** subsequent reads by `git-mirror-policy` SHALL return the new value.

#### Scenario: opencode-forge-policy can read only its existing source
- **WHEN** a token scoped to `opencode-forge-policy` reads
  `secret/gemini/api-key`
- **THEN** the call SHALL succeed
- **WHEN** the same token tries to write that path or read
  `secret/github/token`, `secret/openai/api-key`, or a provider OAuth path
- **THEN** the call SHALL return HTTP 403.

### Requirement: Per-container Vault authentication is short-lived and revocable
<!-- req-id: 8c4d8e4b -->
- **ID**: tillandsias-vault.security.short-lived-tokens@v4
- **Modality**: MUST
- **Measurable**: true
- **Invariants**: [tillandsias-vault.invariant.token-ttl-1h, tillandsias-vault.invariant.tokens-revoked-on-stop, tillandsias-vault.invariant.git-mirror-agent-reauth, tillandsias-vault.invariant.idle-lane-does-not-hold-vault-lock]

Ordinary one-shot enclave containers that need Vault SHALL receive a fresh
client token minted through a one-use AppRole SecretID that expires after 30
seconds. Each role SHALL map to exactly one policy. Every client token,
including tokens minted by Vault Agent, SHALL default to TTL 1h with a maximum
TTL of 24h.

The long-running git mirror is the sole SecretID-lifecycle exception. It SHALL
use the dedicated `git-mirror-agent` AppRole, mapped only to
`git-mirror-policy`, with `secret_id_num_uses=0` and `secret_id_ttl=48h` so the
official Vault Agent can authenticate again after a client token reaches
max_ttl. This TTL is twice the 24h client-token maximum, so at least one
max-TTL re-authentication remains possible while a SIGKILL or host crash cannot
orphan an unlimited server-side credential. The role SHALL explicitly set
`token_num_uses=0`, because Agent auto-auth cannot operate with a limited-use
client token. The AppRole document SHALL be injected through an
issuance-unique Podman secret at
`/run/secrets/vault-approle`; Agent's client-token sink SHALL exist only at
`/tmp/tillandsias-vault-token`. AppRole values and client tokens MUST NOT
appear in environment variables, command-line arguments, logs, or non-tmpfs
bind mounts.

On graceful shutdown, the container SHALL revoke Agent's current client token
and the host SHALL destroy every issued `git-mirror-agent` SecretID through its
retained accessor. Same-process relaunches SHALL use distinct Podman secret
names and retain every accessor rather than overwriting prior lifecycle state.
Ordinary tracked per-container client tokens SHALL continue to be revoked by
the host before exit.

A shared Vault resource lock MAY cover AppRole token minting and Podman-secret
creation, but SHALL be released when minting returns. A resident or idle lane's
secret lease SHALL NOT retain that lock for the lane lifetime, so an exclusive
Vault ensure or heal can acquire the resource after bounded in-flight work.

If the process dies before accessor teardown can run, Vault's role-enforced
SecretID TTL SHALL invalidate the orphan no later than 48h after issuance.
Removing the local Podman secret is defense in depth, not the server-side
expiration boundary. A client token minted before that expiry remains subject
to the existing 24h maximum TTL.

@trace spec:tillandsias-vault, spec:podman-secrets-integration

#### Scenario: Git mirror container receives Vault Agent AppRole material
- **WHEN** a git mirror container starts
- **THEN** the launcher SHALL issue `git-mirror-agent` AppRole material scoped to
  `git-mirror-policy`
- **AND** SHALL create a podman secret named
  `tillandsias-vault-approle-git-mirror-agent-<container-instance>-<issuance>`
- **AND** SHALL mount that secret at `/run/secrets/vault-approle`
- **AND** Vault Agent SHALL maintain the client-token sink at
  `/tmp/tillandsias-vault-token`
- **AND** SHALL set `VAULT_ADDR=https://vault:8200`
- **AND** SHALL trust the enclave CA mounted at `/etc/tillandsias/ca.crt`.

#### Scenario: Agent re-authenticates after client-token max TTL
- **WHEN** the original 1h client token can no longer be renewed because it has
  reached its 24h maximum TTL
- **THEN** Vault Agent SHALL reuse the launch-scoped `git-mirror-agent` SecretID
  for a fresh AppRole login
- **AND** SHALL atomically refresh the tmpfs token sink
- **AND** the next mirror relay SHALL succeed without a container relaunch

#### Scenario: Uncatchable crash loses the accessor registry
- **WHEN** SIGKILL or host loss prevents graceful SecretID-accessor destruction
- **THEN** the issued `git-mirror-agent` SecretID SHALL expire server-side no
  later than 48h after issuance
- **AND** no in-memory registry or local Podman-secret cleanup SHALL be the sole
  expiration boundary
- **AND** any client token minted before SecretID expiry SHALL still have
  `token_max_ttl <= 24h`.

#### Scenario: Credentials are not exposed via env or args
- **WHEN** `podman inspect <container>` is run
- **THEN** the `Env` and `Args` arrays SHALL NOT contain a role ID, SecretID,
  Vault client token, or GitHub token value.

#### Scenario: Idle lane does not starve Vault healing
- **WHEN** a lane has started and retains its scoped Podman-secret lease
- **AND** no AppRole mint operation is in flight
- **THEN** that lane SHALL hold no shared Vault resource lock
- **AND** an exclusive ensure or heal SHALL acquire the lock within its bounded
  contention window.

#### Scenario: Agent credentials are revoked when container stops
- **WHEN** the git mirror container stops
- **THEN** the entrypoint SHALL revoke the current Agent client token
- **AND** the host SHALL destroy each retained SecretID accessor and remove
  each issuance-unique Podman secret
- **AND** later AppRole logins with those SecretIDs SHALL fail.

### Requirement: Forge Vault access is optional and provider-scoped
<!-- req-id: a2769c2c -->
- **ID**: tillandsias-vault.security.forge-offline@v2
- **Modality**: MUST
- **Measurable**: true
- **Invariants**: [tillandsias-vault.invariant.forge-no-broad-vault-token, tillandsias-vault.invariant.opencode-forge-policy-scoped]

Forge containers SHALL NOT receive a broad Vault token. A credentialed provider
lane MAY receive a short-lived AppRole token only when its owning provider spec
names the exact policy and path. A configured OpenCode lane SHALL receive an
`opencode-forge-policy` token through `/run/secrets/vault-token`; an OpenCode
lane with no Gemini key SHALL remain credential-free. Credential values and
derived documents SHALL NOT cross the launcher boundary in argv or logs.

@trace spec:tillandsias-vault

#### Scenario: Configured OpenCode receives only a scoped token
- **WHEN** `secret/gemini/api-key` exists and an OpenCode forge starts
- **THEN** the launcher SHALL mint the `opencode-forge` AppRole lease
- **AND** SHALL mount it read-only at `/run/secrets/vault-token`
- **AND** the launcher argv SHALL contain neither the Gemini key nor
  `OPENCODE_AUTH_CONTENT`.

#### Scenario: Unconfigured OpenCode stays credential-free
- **WHEN** `secret/gemini/api-key` does not exist and an OpenCode forge starts
- **THEN** the launcher SHALL NOT mint or mount an `opencode-forge` token
- **AND** the free Zen and local-model lane SHALL remain available.

### Requirement: Default-image Vault requests verify TLS and keep live tokens off argv
<!-- req-id: 25b85f14 -->

The default forge image's `vault-cli.sh` SHALL verify Vault TLS explicitly and
fail closed when no readable CA is available. Explicit `VAULT_CACERT` and
`CURL_CA_BUNDLE` selections SHALL take precedence. Without either override, a
provider-login container SHALL use its readable
`/etc/tillandsias/ca.crt` mount, while a resident forge SHALL use the composed
`/run/tillandsias/ca-bundle.crt`.

Authenticated curl requests SHALL read the Vault client token from a mode-0600
temporary header file rather than placing it in curl argv. `write-stdin` SHALL
read the secret value and HTTP body from stdin. Live generic-provider and GitHub
login flows SHALL use `write-stdin`; token bytes MUST NOT enter host/Podman
command strings or external-process argv. In-container shell-variable and
shell-builtin staging MAY validate the token and feed `write-stdin`. The
default helper SHALL retain its smaller
`read|write|write-stdin|health` surface and MUST NOT acquire git-mirror-only
Vault Agent lifecycle verbs.

@trace spec:tillandsias-vault, spec:gh-auth-script

#### Scenario: Resident and one-shot login CA shapes both verify
- **WHEN** a default-image Vault request runs without explicit CA environment
  overrides
- **THEN** a readable login-container `/etc` CA SHALL be preferred
- **ELSE** the resident forge's composed `/run` CA bundle SHALL be used
- **AND** absence of a readable selected CA SHALL stop the request before curl.

#### Scenario: Live login token transport is stdin-only
- **WHEN** a generic provider or GitHub login persists a token
- **THEN** the token SHALL flow to `vault-cli.sh write-stdin` on stdin
- **AND** neither the Vault client token nor the provider token SHALL appear in
  curl argv
- **AND** the stored value SHALL still be verified by a Vault read-back.

### Requirement: The Vault store and its unseal material survive every destructive reset; only uninstall removes them
<!-- req-id: ede84d89 -->

A SOFT reset (`--reset-state` on every platform, `--reset-guest` on Linux,
an installer's update reset, `podman system reset --force`, an image wipe)
SHALL leave the Vault store directory and the host-held unseal material
(`vault-shamir-share-v1`, `vault-root-token-v1` in the platform keychain)
exactly as they were. After the reset, a FRESHLY BUILT image and a FRESHLY
CREATED container over the preserved store SHALL take the subsequent-boot
path of the entrypoint, unseal with the preserved share, and every KV secret
written before the reset SHALL be readable. The only code paths permitted to
delete the store or the unseal material are the uninstall and the HARD reset
of a guest regime (`host-state-lifecycle`); `clear_host_vault_credentials`
and its macOS and Windows siblings SHALL be called from those two paths only,
never from a SOFT reset body.

AMENDED 2026-09-27 (1438-pk9j), operator ruling verbatim: "the presence of an
unlocking keyring should be a requirement to survive the vault store." The
share SHALL live ONLY in an unlocking keyring (Secret Service with the login
keyring unlocked, macOS Keychain, Windows Credential Manager; a guest receives
it from the host keyring over the control channel each boot). There is NO
persisted fallback share file: where the keyring is unavailable the share
stays in process memory or on tmpfs for the life of the process and is gone
with it, so that host's store does not survive a reset — and the reset says
so before destroying anything, rather than preserving a store nothing can
open. This confirms 1118-fqfk's direction (fallback share never on
persistent disk) and reverses the 1437-8c6p text that preserved
`fallback_vault-shamir-share-v1` across resets.

Operator directive 2026-09-27, verbatim: "we want to KEEP THE CREDENTIALS,
likely just the VAULT'S STORE, since a newly created vault using the unlock
key still present in the session's keyring should still be able to unlock and
read the credentials." This SUPERSEDES, for the credential subject only, the
2026-09-13 choice recorded under order 900-z3kv ("the documented reset clears
the host-held share, the host starts with no credentials") and its Windows
sibling 804-ckst; it also changes the premise of open packet 1118-fqfk, which
asked `--reset-guest` to wipe the fallback share. The measured cost of the
old choice: `scripts/install.sh` runs `--reset-state` on every install
(1286-4437), so every install since 2026-09-20 has thrown away the operator's
Claude, Codex, Antigravity and GitHub sign-ins and prompted for them again.

The partial-init guard (`launch_vault_container`: a store present with no
32-byte share anywhere is wiped and re-initialised) stays, because an
unreadable store preserves nothing; what changes is that no reset may be the
thing that removed the share.

@trace spec:tillandsias-vault, spec:host-state-lifecycle

#### Scenario: Fresh Vault over the preserved store reads the old credentials
- **WHEN** the operator signs in (`--github-login`, `--claude-login`,
  `--codex-login`, `--agy-login`), then runs any destructive reset, then
  `--init`
- **THEN** the Vault image SHALL be rebuilt and the container recreated
- **AND** the entrypoint SHALL log `subsequent boot: using unseal key from
  secret` and SHALL NOT run `operator init`
- **AND** `secret/github/token`, `secret/claude/oauth`, `secret/codex/oauth`
  and `secret/antigravity/oauth` SHALL return the pre-reset documents
- **AND** the next forge launch of each harness SHALL restore its document
  and SHALL NOT prompt for sign-in.
- Pre-fix result: FAILS on Linux (`run_reset_state` clears the share and the
  store), on macOS (`run_reset_state` clears the Keychain items and the store
  dies with `rootfs.img`) and on Windows (`reset_state_once` clears
  Credential Manager and the store dies with the distro). Applies to SOFT
  resets; a HARD reset is expected to lose the store and is not this scenario.

#### Scenario: Image and container wipe without a reset flag
- **WHEN** every `tillandsias-*` image and container is removed by hand
  (`podman rmi`, `podman rm`, `podman system reset --force`) and Tillandsias
  is launched again
- **THEN** the outcome SHALL be identical to the scenario above, because the
  store is a host directory and the share is in the keychain
- **AND** this is already true on Linux today (positive control:
  `scripts/lua/probe-credential-cold-state.lua` names it CREDENTIAL-WARM).

#### Scenario: Uninstall and HARD reset are the only paths that clear
- **WHEN** `--uninstall` runs, or `--reset-guest` runs on a guest regime
- **THEN** both keychain entries SHALL be removed (uninstall also removes the
  store and audit directories; HARD removes them with the guest)
- **AND** uninstall SHALL remove the store and the entries UNCONDITIONALLY,
  before and regardless of its `[y/N]` question about the rest of
  `~/.tillandsias/` (operator ruling 2026-09-27, verbatim: "Let's wipe the
  unrecoverable vault store during uninstall, together with the host keyring
  entry. That's what an 'UNINSTALL' means for a user."); a kept folder never
  holds a Vault store
- **AND** a source-shape fixture SHALL prove that no SOFT reset body on any
  platform calls a credential clearer (grep `run_reset_state`,
  `run_reset_guest` on Linux, the macOS `run_reset_state`, and the Windows
  SOFT body for `clear_host_vault_credentials`, `clear_guest_vault_credentials`,
  `CLEARED_CREDENTIALS`: zero call sites; the HARD bodies and uninstall are
  the allowed population and are named in the fixture).
- Pre-fix result: FAILS — all three `--reset-state` bodies call one.

#### Scenario: No unlocking keyring, no persisted share, no survival
- **WHEN** the platform keyring is unavailable or locked when the share is
  captured or delivered
- **THEN** no file under `TILLANDSIAS_HOME` or any legacy root SHALL contain
  the share after the process exits (`fallback_vault-shamir-share-v1` and
  `fallback_vault-root-token-v1` SHALL NOT be written to persistent disk)
- **AND** a SOFT reset on a host whose keyring ANSWERS and holds no share
  SHALL print `reset: no unlocking keyring holds vault-shamir-share-v1 — the
  Vault store cannot survive this reset and will be re-initialised at next
  init` (`Absent:REINIT-AT-INIT`) before destroying anything
- **AND** a SOFT reset on a host whose keyring is UNREACHABLE SHALL instead
  keep the store and print the `Unverified:KEEP` line (AMENDED 2026-09-27,
  1443-bs9z, operator: "Unverified:KEEP is ok for a soft reset"); the three
  dispositions and the HARD-reset open question are in `host-state-lifecycle`
- **AND** the next init SHALL decide: unseal if the share is then reachable,
  else re-initialise Vault through the partial-init guard with its own loud
  line.
- Pre-fix result: FAILS — `keychain_set_blocking` writes the two
  `fallback_*` files at mode 0600 into the cache directory whenever the
  keyring call fails or times out.

### Requirement: Every harness credential document has a Vault home and is restored without a prompt
<!-- req-id: 3f67b06a -->

Each coding harness the forge can launch SHALL have exactly one Vault KV path
for its opaque credential document, one harvest path that captures the
document after the operator's first sign-in and after every rotation, and one
restore step in its forge entrypoint that runs before the harness starts.
The set today: Claude (`secret/claude/oauth`), Codex (`secret/codex/oauth`),
Antigravity (`secret/antigravity/oauth`), the GitHub token (`secret/github/token`,
consumed by the git mirror, never by the forge). OpenCode SHALL join the set:
its own auth store (`auth.json` under its data directory, whatever providers
it holds after `opencode auth login`) SHALL be harvested to
`secret/opencode/auth` and restored at launch, alongside the existing
API-key adaptation of `secret/gemini/api-key`. Operator directive 2026-09-27:
"Codex, Antigravity and OpenCode Go credentials must likewise be saved
transparently and survive Vault/container/image wipes and recreation."

@trace spec:tillandsias-vault, spec:default-image

#### Scenario: One sign-in per harness, ever
- **WHEN** the operator signs into a harness once, on any launch path
- **THEN** its document SHALL be in Vault before that session ends
- **AND** every later launch — including after any destructive reset — SHALL
  restore it and start the harness signed in.

#### Scenario: OpenCode's own auth store round-trips
- **WHEN** `opencode auth login` completes inside a forge or a login container
- **THEN** the resulting auth store SHALL be harvested to `secret/opencode/auth`
- **AND** the next OpenCode forge launch SHALL restore it before `opencode`
  starts
- **AND** the restored file SHALL never appear in launcher argv, logs or
  fixtures.
- Pre-fix result: FAILS — OpenCode has no Vault document; only the Gemini API
  key is adapted through `prepare_opencode_vault_auth`.

#### Scenario: A harness with no document prompts once and is harvested
- **WHEN** a harness launches with no document in Vault and no API key
- **THEN** the harness's own sign-in prompt MAY appear (this is the one valid
  prompt)
- **AND** the harvest watcher SHALL capture the document within its poll
  interval of the sign-in completing
- **AND** the permission-bypass consent is NOT part of this document and SHALL
  NOT prompt (see `default-image`).

### Requirement: Codex device sign-in offers a code-free terminal QR
<!-- req-id: 62b2a747 -->

Operator-approved on packet 1475-uif4. While `codex login --device-auth`
prints its device instructions, Tillandsias SHALL render a terminal QR only
for the complete, allowlisted verification URI actually present in that
output. It SHALL leave the CLI's one-time code and instructions visible as
Codex emits them. The QR SHALL never contain the one-time code or a URI with
query, fragment, or extra path bytes. An absent or changed URI SHALL leave
Codex's own device flow usable without inventing a destination. Non-TTY and
`NO_COLOR` output SHALL have no escape codes in the QR.

@trace order:1475-uif4, spec:tillandsias-vault

#### Scenario: Codex emits its known verification page
- **WHEN** Codex prints the verification URI during device sign-in
- **THEN** the same terminal stream SHALL show one QR for that page
- **AND** the one-time code SHALL remain outside the QR, launcher argv, env,
  logs, and telemetry.

#### Scenario: Codex output does not contain a safe verification URI
- **WHEN** Codex prints no URI, a malformed URI, or one with additional
  query or path bytes
- **THEN** Tillandsias SHALL show no QR and SHALL preserve Codex's output.

## Invariants

### Invariant: Vault listener is boundary-scoped
- **ID**: tillandsias-vault.invariant.vault-listener-boundary-scoped
- **Expression**: `vault.listener.container EQ tls://0.0.0.0:8200 AND vault.leaf.sans CONTAINS {vault, localhost, 127.0.0.1} AND (in_vm IMPLIES host_publish EQ none) AND (native_rootless_linux IMPLIES host_publish IN {none, 127.0.0.1:8201:8200})`
- **Measurable**: true

### Invariant: Vault storage is persistent
- **ID**: tillandsias-vault.invariant.vault-storage-persistent
- **Expression**: `host_directory vault_store EXISTS AND is_mounted_at /vault/data AND vault_store NOT_UNDER podman_storage AND (soft_reset PRESERVES vault_store IFF share IN unlocking_keyring) AND fallback_share_file NEVER_ON persistent_disk`
- **Measurable**: true

### Invariant: No passphrase prompt ever
- **ID**: tillandsias-vault.invariant.no-passphrase-prompt-ever
- **Expression**: `vault_unseal_flow EMITS_NO {NSWindow, MessageBox, terminal_password_prompt, file_dialog}`
- **Measurable**: true

### Invariant: Unseal key is tmpfs-only
- **ID**: tillandsias-vault.invariant.unseal-key-tmpfs-only
- **Expression**: `/run/secrets/vault-unseal IS_ON tmpfs AND NEVER persisted to disk`
- **Measurable**: true

### Invariant: CA keys are tmpfs links
- **ID**: tillandsias-vault.invariant.ca-keys-tmpfs-links
- **Expression**: `{intermediate.key, preview-ca.key, vault.key} IS symlink INTO tmpfs AND keyring_entry(ca-key) SEALED_TO sha256(paired_cert) AND legacy_plaintext_key DELETED_NOT_IMPORTED`
- **Measurable**: true

### Invariant: Host keychain storage
- **ID**: tillandsias-vault.invariant.host-keychain-storage
- **Expression**: `vault_unseal_secret_location IN {linux_secret_service, windows_credential_manager, macos_keychain_services}`
- **Measurable**: true

### Invariant: Keychain sanitization
- **ID**: tillandsias-vault.invariant.keychain-sanitization
- **Expression**: `host_launcher.initialize EVENT DELETES stale_unseal_version_keys AND DELETES defunct_installation_unseal_keys`
- **Measurable**: true

### Invariant: Unseal HTTP 400 is classified as a wrong key
- **ID**: tillandsias-vault.invariant.unseal-400-classified
- **Expression**: `vault.unseal.http_status EQ 400 IMPLIES entrypoint.log CONTAINS "FATAL: unseal request returned HTTP 400: wrong key" AND recovery_classifier EQ wrong_key`
- **Measurable**: true

### Invariant: Installation UUID is platform-bound
- **ID**: tillandsias-vault.invariant.installation-uuid-platform-bound
- **Expression**: `installation_uuid_storage IN {linux_0600_config_file, windows_credential_manager, macos_keychain_services}`
- **Measurable**: true

### Invariant: Vault is always-on on Linux
- **ID**: tillandsias-vault.invariant.vault-always-on-linux
- **Expression**: `linux_init ALWAYS STARTS tillandsias-vault`
- **Measurable**: true

### Invariant: Legacy flags are rejected
- **ID**: tillandsias-vault.invariant.legacy-flags-rejected
- **Expression**: `--legacy-keyring-secrets OR --without-vault TRIGGERS fatal_error "flag removed"`
- **Measurable**: true

### Invariant: Policies are defined
- **ID**: tillandsias-vault.invariant.policies-defined
- **Expression**: `vault.policies HAS_KEYS {git-mirror-policy, forge-policy, tray-policy, inference-policy, github-login-policy, claude-login-policy, codex-login-policy, antigravity-login-policy, claude-forge-policy, codex-forge-policy, antigravity-forge-policy, copilot-login-policy, copilot-forge-policy, opencode-forge-policy}`
- **Measurable**: true

### Invariant: forge-policy has no token read capability
- **ID**: tillandsias-vault.invariant.forge-policy-has-no-token-read
- **Expression**: `forge-policy.paths DOES_NOT_CONTAIN secret/*/github/* OR secret/*/token`
- **Measurable**: true

### Invariant: Token TTL is 1h
- **ID**: tillandsias-vault.invariant.token-ttl-1h
- **Expression**: `vault_token.ttl EQ 3600s AND renewable AND max_ttl LE 86400s`
- **Measurable**: true

### Invariant: Idle lane does not hold the Vault resource lock
- **ID**: tillandsias-vault.invariant.idle-lane-does-not-hold-vault-lock
- **Expression**: `approle_secret_lease.fields EXCLUDES ResourceLockGuard AND mint_approle_secret_lease.shared_lock_scope ENDS_AT function_return`
- **Measurable**: true

### Invariant: Git mirror Agent survives client-token max TTL
- **ID**: tillandsias-vault.invariant.git-mirror-agent-reauth
- **Expression**: `role git-mirror-agent MAPS_ONLY git-mirror-policy AND token_num_uses EQ 0 AND secret_id_num_uses EQ 0 AND secret_id_ttl EQ 48h AND crash_orphan_secret_id_lifetime LE 48h AND client_token_sink ON tmpfs AND max_ttl EVENT TRIGGERS reauth WITHOUT container_restart`
- **Measurable**: true

### Invariant: Tokens are revoked on container stop
- **ID**: tillandsias-vault.invariant.tokens-revoked-on-stop
- **Expression**: `container.stop EVENT TRIGGERS vault.token.revoke FOR_THAT_CONTAINER AND git_mirror.stop TRIGGERS secret_id_accessor.destroy FOR_EACH_ISSUANCE`
- **Measurable**: true

### Invariant: Forge has no broad Vault token
- **ID**: tillandsias-vault.invariant.forge-no-broad-vault-token
- **Expression**: `forge_container.vault_policy IN {none, explicitly_named_provider_policy} AND token_transport EQ /run/secrets/vault-token`
- **Measurable**: true

### Invariant: OpenCode forge policy is source-scoped and read-only
- **ID**: tillandsias-vault.invariant.opencode-forge-policy-scoped
- **Expression**: `opencode-forge-policy.capabilities EQ {read secret/data/gemini/api-key}`
- **Measurable**: true

## Litmus Tests

Bind to tests in `openspec/litmus-bindings.yaml`:
- `litmus:vault-auto-unseal-no-prompt` - RETIRED and unbound (2357-5quw): its commands no longer exist, so no test asserts the no-prompt property today.
- `litmus:vault-policy-forge-cannot-read-github-token` - asserts
  forge-policy 403s on token path.
- `litmus:git-mirror-safe-refspec-push` - transitively checks the git mirror
  Vault-token mount shape and safe forwarding contract.
- `litmus:opencode-vault-auth-content` - asserts the read-only OpenCode policy,
  scoped token mount, in-memory auth document, and no-file contract.
- `litmus:git-mirror-vault-agent-auto-auth` - checks the dedicated reusable
  role contract, issuance-unique mount, tmpfs sink refresh, relay recovery,
  and credential non-disclosure.
- `litmus:default-vault-cli-security` - checks resident/login CA selection,
  fail-closed TLS, Vault-token curl-argv exclusion, stdin bodies, and command
  surface separation.
- `litmus:vault-https-shape` - checks that the in-VM service URL has no host
  publish while the native rootless compatibility consumer remains loopback-only.
- `litmus:vault-entrypoint-hardened-shape` - pins explicit unseal HTTP 400
  wrong-key classification and its recovery marker.
- `litmus:vault-recreate-mutex` - proves shared/exclusive exclusion during
  bounded operations and that an idle AppRole secret lease retains no lock.
- `litmus:codex-device-auth-shape` - checks supported Codex device auth and
  opaque stdin-to-Vault document storage.

## Litmus Chain

Smallest actionable boundaries:
`scripts/lua/test-opencode-vault-auth-content.lua`,
`scripts/lua/test-git-mirror-vault-agent-auto-auth.lua`, and
`cargo test -p tillandsias-vault-client`. Linux
default-flow boundary: `cargo test -p tillandsias-headless --features vault`
for the argument/mount shape tests, then a local `tillandsias --init --debug`
smoke to verify in-VM `https://vault:8200` health, no Vault host port mapping,
policy loading, AppRole provisioning, and no-prompt auto-unseal. The native
rootless Linux compatibility smoke additionally verifies that any retained
publish is loopback-only. Windows and macOS hosts reuse the same spec through
their host-shell VM transport once those platform branches wire the thin tray
wrappers into the shared host-shell crate.

## Sources of Truth

- `crates/tillandsias-headless/src/vault_bootstrap.rs` - Linux Phase 6 bootstrap,
  UUID storage, AppRole role provisioning, token minting, and revocation.
- `crates/tillandsias-headless/src/main.rs` - default `--init`,
  `--github-login`, and deprecated flag routing.
- `crates/tillandsias-vault-client` - Vault HTTP client, policy model, and
  auto-unseal helper.
- `images/vault/policies/*.hcl` - shipped ACL policy bodies.
- `cheatsheets/runtime/hashicorp-vault-tillandsias.md` - operational walkthrough
  and verification commands.


## Observability

Annotations referencing this spec can be found by:
```bash
grep -rn "@trace spec:tillandsias-vault" crates/ images/ --include="*.rs" --include="*.sh"
```
