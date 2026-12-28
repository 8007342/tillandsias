<!-- @trace spec:git-mirror-service -->
# git-mirror-service Specification

## Status

status: active

## Purpose

Per-project bare mirror repositories live inside a named Podman volume mounted
at `/srv/git` in the git service container. Git daemon serves clones and pushes
over the enclave network. A pre-receive relay forwards exactly the proposed ref
transaction to the configured upstream with `git push --atomic` before the
mirror acknowledges it locally. GitHub credentials arrive through the Phase
6.5 Vault AppRole path. The git service reads the GitHub token from Vault at
push time via Vault CLI; the token never crosses into a forge container.
## Requirements
### Requirement: Bare mirror repository management
<!-- req-id: 0ceaf9ee -->
The system SHALL create and maintain a bare mirror repository for each project
at `/srv/git/<project>` inside the git service container, backed by the named
Podman volume `tillandsias-mirror-<project>`. The mirror SHALL be initialized
idempotently, SHALL store the configured upstream URL as `origin` when one is
available, and SHALL survive git service container restarts.

@trace spec:git-mirror-service

#### Scenario: Project with remote origin
- **WHEN** a project directory is a git repo with a configured remote `origin`
- **AND** no mirror exists for this project
- **THEN** the git service SHALL create `/srv/git/<project>` via `git init --bare`
- **AND** SHALL configure the mirror's `origin` remote to the host project's remote URL

#### Scenario: Project with local-only git repo
- **WHEN** a project directory is a git repo without a remote `origin`
- **AND** no mirror exists for this project
- **THEN** the git service SHALL create `/srv/git/<project>` via `git init --bare`
- **AND** the pre-receive hook SHALL accept the update as durable local-only state
- **AND** forge pushes SHALL remain persisted in the bare mirror volume

#### Scenario: Project directory is not a git repo
- **WHEN** a project directory does not contain a `.git` directory
- **THEN** the system SHALL run `git init` and create an initial commit in the project directory
- **AND** then create a bare mirror from the initialized repo

#### Scenario: Mirror already exists
- **WHEN** a mirror already exists for the project
- **THEN** the git service SHALL preserve existing refs and objects
- **AND** SHALL refresh the mirror's `origin` remote from the launcher-provided URL when one is available
- **AND** SHALL re-apply the mandatory receive configuration and refresh the
  Tillandsias-owned hooks on every service start

### Requirement: Git daemon serves mirrors on enclave network
<!-- req-id: c44c1dba -->
The git service container SHALL run `git daemon` with `--export-all --enable=receive-pack` on the enclave network. Forge containers SHALL clone from `git://git-service/<project>` where `git-service` resolves via the enclave network DNS.

@trace spec:git-mirror-service

#### Scenario: Forge container clones from mirror
- **WHEN** a forge container starts
- **THEN** it SHALL be able to run `git clone git://git-service/<project>` and receive a full working copy

#### Scenario: Forge container pushes to mirror
- **WHEN** a forge container runs `git push origin <branch>`
- **AND** the mirror has a configured upstream
- **THEN** the push SHALL succeed only after the upstream atomically accepts the proposed refs
- **AND** the commits SHALL then be persisted in the bare mirror volume

The `git://` receive-pack listener is an interim anonymous enclave write path.
Network placement SHALL NOT be described as client authentication: any enclave
peer can still create or fast-forward refs and cause the privileged relay to
carry them upstream. The receive hardening below contains ref-deletion and
branch-rewind risk; orders 322/451 own the authenticated, authorized
replacement.

#### Scenario: Forge launcher installs one standard global Git config
- **WHEN** any forge agent launcher starts a container
- **THEN** it SHALL generate the Tillandsias-owned mirror and quarantine config through one shared generator
- **AND** SHALL bind-mount that file read-only at `/home/forge/.gitconfig`
- **AND** SHALL NOT set `GIT_CONFIG_GLOBAL` in the container environment
- **AND** `git config --global --show-origin` SHALL report `/home/forge/.gitconfig`

#### Scenario: Forge commits use GitHub Login identity
- **WHEN** a forge container starts after GitHub Login saved a git identity
- **THEN** the launcher SHALL inject `GIT_AUTHOR_NAME`, `GIT_AUTHOR_EMAIL`,
  `GIT_COMMITTER_NAME`, and `GIT_COMMITTER_EMAIL`
- **AND** the entrypoint SHALL configure repo-local `user.name` and
  `user.email` after entering the project
- **AND** commits created by Codex, OpenCode, OpenCode Web, Claude, or the
  maintenance terminal SHALL use that identity before pushing to the mirror

#### Scenario: Multiple forge containers clone independently
- **WHEN** two forge containers clone the same project mirror
- **THEN** each SHALL have an independent working tree
- **AND** pushes from one SHALL be visible to the other after fetch

### Requirement: Existing-volume receive hardening
<!-- req-id: cb3af92c -->
On every service start, including when the named mirror volume already exists,
the git service SHALL set `receive.denyNonFastForwards=true`,
`receive.denyDeletes=true`, and `receive.fsckObjects=true`. Because receive-pack
runs `pre-receive` before it applies its branch receive configuration, the hook
SHALL reject every ref deletion and every non-fast-forward branch update before
invoking the privileged upstream relay. `receive.denyDeletes` is branch-scoped
in practice, so it remains a final defense for heads rather than a substitute
for the all-ref pre-relay decision.

Before relay, the hook SHALL also validate every transaction record against the
repository's actual object format and ref state: records contain exactly three
fields; object IDs have the derived SHA-1/SHA-256 width and hexadecimal grammar;
refnames are canonical full `refs/*` names accepted by `git check-ref-format`;
each ref appears at most once; every nonzero new object exists; every proposed
branch tip resolves to a commit; and each old object ID exactly equals the
current ref (or a zero old ID names a ref that does not yet exist). Native
receive-pack repeats validation after pre-receive. These checks contain the
enumerated malformed/stale-input classes; they do not prove that no later
native validation or ref-lock race can reject after relay. Packet 610-txvr owns
eliminating that remaining transaction-boundary gap.

This containment deliberately makes ref deletion unavailable through the
anonymous daemon path. Any lane-exit or garbage-collection feature that needs
to delete `agent/*` branches or other refs SHALL use a separately authenticated,
policy-authorized mechanism and MUST NOT weaken this gate. The
reject-every-deletion containment supersedes the former allowance of at most 10
deletions per relay transaction and the `TILLANDSIAS_ALLOW_BULK_DELETE`
override, which `litmus-git-mirror-safe-refspec-push.yaml:24` already asserts
is absent from `relay-refs.sh`.

@trace spec:git-mirror-service

#### Scenario: Existing permissive mirror is restarted
- **WHEN** a named volume contains a mirror configured by an older image with
  permissive or missing receive settings
- **THEN** the next service start SHALL set all three mandatory receive keys to
  `true` without changing existing refs or objects
- **AND** a second start SHALL produce the same configuration and ref state

#### Scenario: Ref deletion is rejected before relay
- **WHEN** a push proposes a zero new object ID for any ref, including a branch,
  tag, custom namespace, or one member of a mixed transaction
- **THEN** pre-receive SHALL reject the complete transaction before invoking
  the relay helper
- **AND** the mirror and upstream ref sets SHALL remain byte-identical

#### Scenario: Branch rewind is rejected before relay
- **WHEN** a push proposes an update to `refs/heads/*` whose old object is not
  an ancestor of its new object
- **THEN** pre-receive SHALL reject the complete transaction before invoking
  the relay helper
- **AND** the mirror and upstream ref sets SHALL remain byte-identical

#### Scenario: Fabricated transaction state is rejected before relay
- **WHEN** a transaction supplies a stale old object ID that differs from the
  current ref even if that stale object is an ancestor of the proposed update
- **OR** it supplies an invalid, non-`refs/*`, or duplicate refname, malformed
  object ID, unavailable proposed object, extra field, or non-commit branch tip
- **THEN** pre-receive SHALL reject the complete transaction before relay
- **AND** the mirror and upstream ref sets SHALL remain byte-identical

#### Scenario: SHA-256 deletion uses the repository's zero object ID
- **WHEN** the bare repository uses SHA-256 object IDs
- **AND** a transaction supplies its 64-hex zero new object ID
- **THEN** pre-receive SHALL classify it as deletion and reject before relay
- **AND** production hook/relay/startup code SHALL NOT assume a 40-hex zero ID

#### Scenario: Ordinary fast-forward remains available
- **WHEN** a push proposes a valid fast-forward branch update
- **THEN** pre-receive SHALL invoke the relay exactly once
- **AND** the acknowledged push SHALL converge the mirror and upstream refs

### Requirement: Pre-receive relay verifies acknowledgement durability
<!-- req-id: 6353649b -->
The bare mirror SHALL preserve receive-pack's complete `oldsha newsha refname`
transaction, validate local policy, and invoke the Tillandsias relay helper
from `pre-receive`. The relay helper SHALL construct explicit refspecs for
exactly those refs and SHALL issue one `git push --atomic` to `origin`. The
mirror SHALL acknowledge and commit its local ref transaction only after the
configured upstream accepts the complete atomic transaction. `post-receive`
SHALL perform bookkeeping only and MUST NOT be the relay authority because its
exit status cannot change receive-pack's result. The relay MUST NOT run
`git push --mirror`, `git push --all`, or touch an unmentioned upstream ref.
If no upstream is configured, the pre-receive hook SHALL explicitly classify
the update as durable local-only state.

@trace spec:git-mirror-service

#### Scenario: Push is acknowledged only after upstream acceptance
- **WHEN** a forge container pushes to the mirror
- **AND** the mirror has a remote `origin` configured
- **THEN** the pre-receive relay SHALL push only the stdin-provided refs using
  one atomic transaction of explicit `<newsha>:<refname>` refspecs
- **AND** receive-pack SHALL report success only after that relay succeeds
- **AND** SHALL log the update/deletion counts and verified result via `--log-git`

#### Scenario: Unmentioned upstream refs are never touched
- **WHEN** a forge push updates `refs/heads/feature-a`
- **AND** the upstream repository has `refs/heads/main`, `refs/heads/release`,
  and tags that are absent from the sparse mirror
- **THEN** the relay helper SHALL NOT delete, force-update, or rewrite any
  upstream ref except `refs/heads/feature-a`
- **AND** the hook source SHALL contain a guard explaining that `--mirror` is forbidden

#### Scenario: Relay helper independently refuses deletion
- **WHEN** the relay helper receives any deletion directly or as one member of
  a mixed transaction
- **THEN** it SHALL reject the complete transaction without invoking upstream
- **AND** no environment override SHALL enable deletion through the service
  credential

#### Scenario: Relay helper cannot reinterpret transaction text as push argv
- **WHEN** a direct caller appends whitespace plus a delete refspec, `--force`,
  or any fourth field to a nominal update record
- **THEN** the helper SHALL reject the record as malformed before fetch or push
- **AND** the helper SHALL independently repeat ref/OID/current-state validation
- **AND** SHALL construct each refspec as one quoted positional argument and run
  `git push --atomic` with quoted `"$@"`, never an unquoted aggregate string

#### Scenario: Push to local-only mirror
- **WHEN** a forge container pushes to the mirror
- **AND** the mirror has no remote `origin`
- **THEN** the pre-receive hook SHALL classify and accept a durable local-only update
- **AND** post-receive SHALL NOT label the update upstream-verified

#### Scenario: Remote push fails (missing or expired credentials)
- **WHEN** the pre-receive relay has an HTTPS upstream without a readable Vault credential
- **OR** the atomic upstream push fails (e.g., 401 Unauthorized)
- **THEN** the hook SHALL fail without an interactive prompt and log a redacted error
- **AND** the forge's `git push` SHALL return non-zero
- **AND** neither the mirror nor upstream SHALL partially update the proposed refs
- **AND** the user can refresh credentials via "GitHub Login" in the tray

### Requirement: Reconciliation fetch never clobbers exported refs
<!-- req-id: 85f3a329 -->
The mirror's startup reconciliation `git fetch origin` SHALL update remote-tracking refs
(`refs/remotes/origin/*`) only and SHALL NOT map upstream branches or tags onto
the mirror's exported `refs/heads/*` or `refs/tags/*`. The bare repo's
`remote.origin.fetch` SHALL be `+refs/heads/*:refs/remotes/origin/*` with
`remote.origin.tagOpt=--no-tags`. A newly initialized empty mirror SHALL be
seeded once with an explicit `+refs/heads/*:refs/heads/*` and
`+refs/tags/*:refs/tags/*` refspec so clones over the git daemon observe heads
and tags. The unsafe all-refs direct mapping (`+refs/*:refs/*`) SHALL NOT be
restored.

@trace spec:git-mirror-service

#### Scenario: One push converges mirror and upstream
- **WHEN** a forge pushes a new commit to the mirror while upstream is stale
- **THEN** the pre-receive relay SHALL leave the proposed local
  `refs/heads/*` transaction intact
- **AND** after the acknowledged relay the mirror and upstream SHALL advertise the same
  SHA without requiring a second identical push

#### Scenario: Startup retry forwards a locally stranded commit
- **WHEN** a prior session left a commit in the mirror that never reached upstream
- **AND** the startup retry loop reconcile-fetches before re-pushing
- **THEN** the fetch SHALL NOT reset the mirror's exported head to the stale
  upstream SHA
- **AND** the stranded commit SHALL be forwarded to upstream

### Requirement: GitHub token delivery uses Vault AppRole
<!-- req-id: 855fea8b -->
The long-running git service container SHALL receive launch-scoped AppRole
material for the dedicated `git-mirror-agent` role, which maps only to
`git-mirror-policy`. The launcher SHALL mount that material as one Podman
secret at `/run/secrets/vault-approle`; the official Vault Agent SHALL
authenticate, renew each client token, and re-authenticate after the original
token reaches its 24h maximum TTL. The reusable SecretID SHALL have a 48h
server-side TTL so a lost host process cannot orphan it indefinitely. Agent
SHALL write the current client token
only to the tmpfs sink `/tmp/tillandsias-vault-token`. The hook SHALL read the
GitHub token from Vault at `secret/github/token` through `vault-cli` only at
push time. No AppRole value, Vault token, GitHub token, D-Bus socket, keyring
API, bind-mounted token file, or askpass helper SHALL cross into a forge
container or appear in process arguments, environment variables, or logs. The
deprecated `--legacy-keyring-secrets` fallback was removed in v0.3.

@trace spec:git-mirror-service

#### Scenario: Vault Agent AppRole mount on launch
- **WHEN** the git service container is launched and Vault is running
- **THEN** the launcher SHALL issue a role ID and reusable SecretID for
  `git-mirror-agent`, scoped to `git-mirror-policy`
- **AND** the SecretID SHALL permit unlimited uses within a finite 48h TTL
- **AND** the container SHALL receive
  `--secret=<issuance-unique>,target=vault-approle,uid=1000,gid=1000,mode=0400`
- **AND** the bootstrap SHALL split `/run/secrets/vault-approle` into mode-0400
  role-ID and SecretID files on tmpfs without placing either value in argv or env
- **AND** the container SHALL receive `VAULT_ADDR=https://vault:8200` and
  `VAULT_ROLE=git-mirror-agent`

#### Scenario: Mirror client token reaches max TTL
- **WHEN** the current git-mirror Vault client token reaches max_ttl
- **THEN** Vault Agent SHALL perform another AppRole login without restarting
  the git service container
- **AND** SHALL replace `/tmp/tillandsias-vault-token` with the new token
- **AND** the next relay push SHALL obtain the current GitHub credential through
  `git-credential-tillandsias`
- **AND** that relay SHALL succeed without operator action when the upstream
  credential and repository state are otherwise valid

#### Scenario: AppRole auto-auth cannot be provisioned
- **WHEN** the launcher cannot issue or mount `git-mirror-agent` AppRole material
- **THEN** it SHALL refuse to launch a credentialed project mirror
- **AND** SHALL name the auto-auth mint failure before a forge begins work

#### Scenario: Relay helper reads the GitHub token from Vault
- **WHEN** the git service's pre-receive relay pushes to an HTTPS origin
- **AND** Vault Agent has written `/tmp/tillandsias-vault-token`
- **THEN** the hook SHALL run `vault-cli read -field=token secret/github/token`
- **AND** Git SHALL obtain that token through the credential-helper stdin/stdout protocol
- **AND** inherited credential helpers SHALL be reset before the Tillandsias helper
- **AND** the token SHALL not appear in process arguments, environment variables, or logs

### Requirement: Mirror AppRole credential never outlives its container unattended
<!-- req-id: 47699fdb -->
The git service container's lifetime is bounded by its forges, not by time,
while its SecretID expires after a fixed 48h. The host SHALL therefore rotate
mirror credentials on its own, before they lapse, with no agent or operator
in the loop. A mirror whose Vault Agent can no longer authenticate SHALL be
treated as a defect the host repairs, not a condition it only reports.

Incident 2026-12-04 (escriba on calmecacpilli): mirror started 2026-11-28T20:42Z,
SecretID lapsed, last client token hit max_ttl at 2026-12-01T19:23Z (~48h+22.7h),
Agent re-login failed "invalid role or secret ID", the retry loop tripped
Vault user-lockout, and every forge push was rejected for ~3 days until a host
agent intervened by hand.

@trace spec:git-mirror-service

#### Scenario: SecretID approaches expiry under a running mirror
- **WHEN** a running git service container's SecretID age reaches
  SecretID TTL minus client-token max_ttl (24h for 48h/24h)
- **THEN** the host lifecycle (tray, `--ensure-enclave`, or the lane launcher
  heartbeat, whichever runs first) SHALL issue a fresh SecretID and recreate the
  mirror container between relay transactions, preserving its repository volume
- **AND** SHALL destroy the superseded SecretID accessor only after the new
  container's Agent has written a valid token
- **AND** no Vault client token SHALL ever be in use whose SecretID can no
  longer re-authenticate

#### Scenario: Mirror Agent is already unauthenticated
- **WHEN** the mirror publishes `upstream-auth:agent-unauthenticated`
- **THEN** the next `--ensure-enclave`, tray tick, or lane launch SHALL
  recreate that mirror with fresh AppRole material instead of reporting
  `ok:enclave-ensured`
- **AND** SHALL wait out or clear the AppRole user-lockout for that role
  before the new Agent's first login
- **AND** SHALL NOT touch the GitHub credential or prompt for GitHub Login

#### Scenario: Agent re-login keeps failing
- **WHEN** the mirror's Vault Agent AppRole login fails with
  "invalid role or secret ID"
- **THEN** the mirror SHALL stop retrying after fewer attempts than Vault's
  user-lockout threshold and publish `agent-unauthenticated`
- **AND** SHALL NOT trip the lockout that would block its own replacement

### Requirement: Git service container lifecycle
<!-- req-id: b7e7e755 -->
The git service container SHALL be started per-project when the first forge container launches and stopped when all forge containers for that project stop. The container name SHALL be `tillandsias-git-<project>`.

@trace spec:git-mirror-service

#### Scenario: Git service starts with first forge
- **WHEN** a forge container is launched for a project
- **AND** no git service is running for that project
- **THEN** the system SHALL start `tillandsias-git-<project>` before launching the forge

#### Scenario: Git service stops when last forge stops
- **WHEN** the last forge container for a project stops
- **THEN** the system SHALL stop `tillandsias-git-<project>`

### Requirement: Git accountability window
<!-- req-id: b760fa84 -->
All git mirror operations SHALL be logged to the `--log-git` accountability window. Events SHALL include mirror creation, fetch, clone, push, and remote push results. No credentials SHALL appear in logs.

@trace spec:git-mirror-service, spec:runtime-logging

#### Scenario: Mirror creation logged
- **WHEN** a mirror is created for a project
- **THEN** the system SHALL log `[git] Mirror created: <project>` with `@trace spec:git-mirror-service`

#### Scenario: Remote push result logged
- **WHEN** a pre-receive relay pushes to remote
- **THEN** the system SHALL log the redacted atomic relay result with `@trace spec:git-mirror-service`

### Requirement: Mirror → host working-copy auto-sync on push
<!-- req-id: c2b3c49f -->

The tray SHALL trigger a fast-forward attempt on the host working copy at `<watch_path>/<project>` for every successful push to the enclave bare mirror at `$CACHE_DIR/tillandsias/mirrors/<project>`. The sync MUST be event-driven by a filesystem watcher on the mirrors root; polling is forbidden in every trigger path (startup, watcher, shutdown). The first matching `scanner.watch_paths` entry wins.

#### Scenario: Forge push propagates to host working copy
- **WHEN** a forge container pushes a new commit to its enclave mirror
- **AND** the host has a clean working copy of the project at
  `<watch_path>/<project>`
- **AND** the host's current branch is a strict ancestor of the mirror's
  corresponding branch
- **THEN** within 1 second the filesystem watcher detects the ref update
  under `refs/heads/` or `packed-refs`
- **AND** the tray runs `git fetch <mirror_dir>` + `git merge --ff-only`
  in the host working copy
- **AND** the working-tree files update to reflect the new commit
- **AND** the event is logged with `accountability=true` and the fields
  `project`, `branch`, `from`, `to`

#### Scenario: No polling anywhere in the sync path
- **WHEN** auditing `src-tauri/src/mirror_sync.rs` and call sites
- **THEN** no `tokio::time::interval` / `std::thread::sleep` loop drives
  the sync cadence
- **AND** the only triggers are (1) tray startup, (2)
  `notify::recommended_watcher` kernel events, and (3) `shutdown_all`
- **AND** the debounce window inside the watcher (500 ms) coalesces
  rapid event bursts but does not poll — it is reset by incoming events,
  not a timer

### Requirement: Mirror sync never clobbers user work
<!-- req-id: 7bac5679 -->

The sync SHALL be strictly non-destructive with respect to the user's
host working copy. In every case below the sync SHALL skip, log the
reason at debug/info level, and leave the host untouched:

- Uncommitted changes in the host working tree (`git status --porcelain`
  is non-empty).
- Host is on a detached HEAD, in the middle of a rebase, merge, or bisect.
- Host branch has commits the mirror does not (fast-forward impossible).
- The host branch does not exist on the mirror at all.
- The host path exists but is not a git working copy.
- The host working copy does not exist.

`git merge --ff-only` is the enforcement — if it returns non-zero for
any reason, we report the typed `SyncResult` and do not retry with any
lossy strategy (no `--hard`, no `--force-with-lease`, no rebase).

#### Scenario: Dirty working tree short-circuits
- **WHEN** the host has `git status --porcelain` non-empty
- **THEN** `sync_project` returns `SyncResult::HostDirty`
- **AND** the working tree is not modified by the sync
- **AND** no `git merge`, `git reset`, or `git checkout --force` is run

#### Scenario: Diverged branch short-circuits
- **WHEN** the host branch has one commit the mirror does not AND the
  mirror has a different commit the host does not
- **THEN** `sync_project` returns `SyncResult::HostDiverged`
- **AND** neither side's history is rewritten

#### Scenario: Absent host is not auto-created
- **WHEN** a mirror exists for project X but no `<watch_path>/X` exists
  on the host
- **THEN** `sync_project` returns `SyncResult::HostAbsent`
- **AND** no directory is created on the host
- **AND** no clone is performed (user must explicitly `git clone` when
  they want a local checkout)

### Requirement: Tray startup sweeps all mirrors
<!-- req-id: 558e844a -->

On tray startup, the tray SHALL run one `sync_project` call for every
directory found under `$CACHE_DIR/tillandsias/mirrors/`, iterating the
configured `scanner.watch_paths` to find the corresponding host working
copy. This catches any push that landed in the mirror after the last
session exited but before the host was synced (e.g. tray crash between
mirror receive and working-copy fast-forward).

#### Scenario: Startup sweep catches stranded commits
- **WHEN** the tray starts and a project's mirror has
  `refs/heads/main` ahead of the host's `main`
- **AND** the host is clean and on `main`
- **THEN** the startup sweep fast-forwards the host before the menu
  is first rendered
- **AND** the watcher is armed for subsequent event-driven syncs

### Requirement: Tray Quit triggers a final sync
<!-- req-id: f390c9b5 -->

`shutdown_all()` SHALL run a `sync_all_projects` sweep BEFORE stopping
containers. This ensures any push that landed in the last ~500 ms
(inside the inotify debounce window) reaches the host before the mirror
or git-service containers disappear, closing the gap between "in-flight
event" and "gone container".

#### Scenario: Quit-time sync covers the inotify debounce window
- **WHEN** a forge pushes a commit ≤500 ms before the user clicks
  tray Quit
- **THEN** the inotify debounce may not have fired yet when `shutdown_all`
  starts
- **AND** `shutdown_all` runs `sync_all_projects` synchronously before
  tearing containers down
- **AND** the host working copy receives the fast-forward
- **AND** the subsequent container teardown does not disturb the already-
  synced state


### Requirement: Per-project transparency — no hardcoded project names
<!-- req-id: b1ad9338 -->

All code paths that reference the project's name in mirror paths, checkout
paths, container names, volume names, or git config SHALL use a dynamic
variable (`$PROJECT`, `$TILLANDSIAS_PROJECT`, or `<project>` placeholder)
rather than a hardcoded string. The system SHALL work identically for any
GitHub project the host user has cloned, without source changes.

@trace spec:git-mirror-service

#### Scenario: Any GitHub project works without code changes
- **WHEN** a user clones `https://github.com/<user>/<repo>` and launches
  the forge for that project
- **THEN** the git service SHALL create `/srv/git/<repo>` (not
  `/srv/git/tillandsias` or any other hardcoded name)
- **AND** the forge's `insteadOf` rule SHALL include `<repo>` in the mirror URL
- **AND** the pre-receive relay SHALL forward pushes to
  `https://github.com/<user>/<repo>` (the project's actual remote)

#### Scenario: Forge transparency — agents never configure git
- **WHEN** an agent runs inside the forge
- **THEN** `git push`, `git fetch`, and `git clone` SHALL work with zero
  agent-side configuration
- **AND** the agent SHALL see the original GitHub URL in `git remote -v`
- **AND** the agent SHALL NOT need to know about the mirror, Vault tokens,
  or the proxy

### Requirement: Repository-local Git metadata is bidirectionally quarantined
<!-- req-id: b78ddc0a -->

For a host-mounted checkout, the forge SHALL use a writable forge-owned Git
administration directory instead of the host checkout's `.git` directory.
The host worktree, object database, and loose refs SHALL remain shared through
ordered nested mounts. Host repository config, hooks, index, credentials, and
URL rewrites SHALL NOT be visible in the forge, and forge-local Git config
writes SHALL NOT modify the host checkout. Automatic ref packing SHALL be
disabled while loose refs are shared with a private `packed-refs` snapshot.

@trace spec:git-mirror-service

#### Scenario: Forge-local config write cannot poison the host checkout
- **WHEN** a forge runs `git config --local user.x y` or adds a local
  `url.*.insteadOf` rule
- **THEN** the write SHALL succeed against the forge-owned config
- **AND** the host checkout's `.git/config` SHALL remain byte-identical
- **AND** host credential helpers, includes, hooks, and URL rewrites SHALL be
  absent from the forge's effective local config
- **AND** a forge fetch, commit, and push SHALL update the shared objects and
  refs and converge the configured upstream

#### Scenario: Host platforms use one in-guest Git and trust implementation
- **WHEN** Linux launches a forge directly, macOS launches one through its VZ
  guest, or Windows launches one through WSL
- **THEN** every lane SHALL execute the same `tillandsias-headless` forge
  launcher and default image
- **AND** host tray and VM provisioning code SHALL NOT inject a platform-local
  Git configuration path or per-client CA environment override
- **AND** live verification on each host SHALL report the standard
  `/home/forge/.gitconfig` origin, the Tillandsias mirror redirect, and working
  Git/TLS clients without a host configuration edit

## Litmus Tests

Bind to tests in `openspec/litmus-bindings.yaml`:
- `litmus:enclave-isolation` — Verify git service is enclave-only and credentials never leak
- `litmus:git-mirror-relay-verified-ack` — Verify missing credentials fail the client push, successful relay converges, and multi-ref rejection is atomic.
- `litmus:git-mirror-safe-refspec-push` — Verify pre-receive and startup retry paths forbid `--mirror`/`--all`, build explicit refspecs, and reject deletion.
- `litmus:git-mirror-existing-volume-hardening` — Verify an existing permissive
  mirror is hardened on two idempotent starts, ref deletion/branch rewind stops
  before relay with byte-identical refs, and an ordinary fast-forward converges.
- `litmus:git-mirror-ref-convergence` — Verify the reconcile fetch lands in remote-tracking refs only (one push converges mirror + upstream; startup retry forwards a stranded commit; empty-mirror seeding stays cloneable).
- `litmus:git-mirror-vault-agent-auto-auth` — Verify AppRole material stays
  off argv/env, a relay consumes a refreshed Agent token after the original
  generation expires, and a missing sink fails closed before recovering.
- `litmus:forge-gitconfig-bidirectional-quarantine` — Verify writable forge-local config isolation while fetch, commit, object/ref sharing, and push remain functional.
- `litmus:forge-config-trust-cross-platform-parity` — Verify the shared VZ/WSL guest path has no host override and Linux live config/trust behavior passes; sibling-host packets own live macOS/Windows evidence.

Gating points:
- Bare mirror created at `/srv/git/<project>` inside `tillandsias-mirror-<project>` on first launch
- git daemon serves clones from enclave network only; external clones fail
- Pre-receive relays only changed refs atomically and fails acknowledgement when the configured upstream fails
- Post-receive performs bookkeeping only and cannot establish relay success
- Startup retry uses the same Vault-backed atomic relay helper, never `--mirror` or `--all`
- Every startup applies mandatory receive hardening; pre-receive rejects all ref
  deletion and branch rewind before relay while ordinary fast-forwards converge
- Reconcile fetch maps upstream into `refs/remotes/origin/*` only; empty mirrors seeded with an explicit heads/tags refspec (one push converges mirror + upstream)
- Vault Agent auto-auth through the dedicated `git-mirror-agent` role is the
  only long-running mirror credential path (legacy keyring fallback removed in v0.3)
- Forge containers cannot access any credentials (no D-Bus, no token files, no git config)
- Host and forge repository-local Git config are isolated through the writable `.git` facade while objects and refs remain shared
- Mirror sync event-driven by filesystem watcher, zero polling
- Sync skips if host has uncommitted changes, diverged branch, or detached HEAD
- Tray startup sweeps all mirrors and syncs host working copies that are clean and ahead

## Sources of Truth

- `cheatsheets/utils/git-workflows.md` — Git Workflows reference and patterns
- `cheatsheets/runtime/unix-socket-ipc.md` — Unix Socket Ipc reference and patterns

## Observability

Annotations referencing this spec can be found by:
```bash
grep -rn "@trace spec:git-mirror-service" src-tauri/ scripts/ crates/ images/ --include="*.rs" --include="*.sh"
```
