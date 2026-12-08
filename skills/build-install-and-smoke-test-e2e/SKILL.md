---
name: build-install-and-smoke-test-e2e
description: Build, install, and DESTRUCTIVELY smoke-test the current Tillandsias checkout on the host you are running on — Linux (Podman), macOS (Virtualization.framework VM), or Windows (WSL2). Detects the OS, builds + installs the locally built tray, irreversibly destroys the host's runtime substrate (Podman store / macOS VM dir / WSL2 distro), re-provisions from a pristine state, and — on Linux only — launches the forge with `/meta-orchestration`. Every issue observed is filed as a `plan/issues/` work packet.
---

> **Disk preflight (order 1878-2cwt, D5).** Before creating a worktree or
> starting a build, run
> `tillandsias-plan disk-preflight --repo <checkout> --target <where it writes>`
> (add `--l0` for the forge's source tmpfs). It removes only clean, pushed
> worktrees, oldest first. On `refused:disk-low:...` stop and report it;
> do not delete anything by hand.

# Build, Install, and Smoke Test End-to-End (OS-aware)

Validate the current checkout as a locally built operator workflow on **this
host's native runtime**. The flow is the same shape on every OS — build +
install the local tray, destroy the runtime substrate, re-provision from
nothing, observe — but the concrete commands differ per platform. Run every
gate in order and **stop at the first failure**.

| Host    | Branch         | Build               | Runtime substrate destroyed (DESTRUCTIVE)                                  | Cold re-provision        | Forge lane |
| ------- | -------------- | ------------------- | -------------------------------------------------------------------------- | ------------------------ | ---------- |
| Linux   | `linux-next`   | `./build.sh --ci-full --install` | scoped substrate wipe (`scripts/lua/tillandsias-substrate-reset.lua`)| `tillandsias --init`     | yes        |
| macOS   | `osx-next`     | `scripts/build-macos-tray.sh`    | `rm -rf ~/Library/Application Support/tillandsias` + `~/Library/Caches/tillandsias` | `…tillandsias-tray --provision` | no (N/A)   |
| Windows | `windows-next` | `scripts/build-windows-tray.ps1` | `wsl --unregister tillandsias` (+ cached rootfs + `vault-shamir-share-v1` / `vault-root-token-v1` from Credential Manager, keeping `tillandsias-vm-uuid`) | tray cold launch / `--provision` | no (N/A)   |

This skill is for local-build install testing. On immutable Linux
(`/run/ostree-booted` or `rpm-ostree` present), do not run this skill; use
`/smoke-curl-install-and-test-e2e` instead. Mutable Linux, macOS, and Windows
hosts run this skill for their native local build/install path.

> Architecture note: on macOS the runtime substrate is **not** a Podman/Docker
> store and **not** Apple's `apple/container` per-container product — it is a
> single long-lived Linux VM that the tray drives directly through
> `Virtualization.framework` (`VZVirtualMachine` + virtio-vsock control wire),
> mirroring the single-VM model WSL2 gives Windows. See
> `plan/issues/apple-containerization-evaluation-2026-06-14.md` for why we use
> Virtualization.framework directly rather than `apple/container`.

## Destructive operation

This skill intentionally and irreversibly destroys the host's container/VM
runtime state. The operator selected this skill with that behavior understood.
**Do not ask for confirmation before the destruction step.**

On Tillandsias smoke hosts, destructive runtime reset is not merely allowed; it
is a required precondition for the idempotence test.
Pre-authorise the reset by prefixing the reset command with exactly `TILLANDSIAS_DESTRUCTIVE_RESET_OK=1 TILLANDSIAS_SKILL=build-install-and-smoke-test-e2e` (1462-qvxj). The consent
engine (1443-9f5w) and the Bash-tool bridge honour ONLY that pair, on bare
metal, for a SOFT reset: unset is not `1`, and a skill name alone never
authorises a wipe. Without both, the reset is asked, not skipped. With it set,
run the reset. Do not stop,
skip, or file a blocker because Podman will be wiped. Only refuse the reset when
the environment explicitly sets `TILLANDSIAS_DESTRUCTIVE_RESET_OK=0`.

- **Linux** — `scripts/lua/tillandsias-substrate-reset.lua --apply` deletes every
  container, image, volume, network and secret Tillandsias OWNS (name prefix
  `tillandsias-`, label `tillandsias.*`, image `localhost/tillandsias-*`),
  including the Vault sealed store and every project mirror volume. It never
  touches a container labelled `com.github.containers.toolbox` (2679-v7nr: the
  old `podman system reset --force` took the host's `tillandsias-builder`).
- **macOS** — deleting `~/Library/Application Support/tillandsias/` removes the
  VM disk (`rootfs.img`, `rootfs.qcow2`), `nvram.bin`, and `cidata.iso`; the
  next `--provision` re-downloads the Fedora cloud rootfs (multi-GB) and
  re-materializes the ext4 disk from scratch — this can take many minutes.
- **Windows** — `wsl --unregister tillandsias` deletes the WSL2 distro and its
  backing VHDX irreversibly. It does NOT touch Windows Credential Manager, so
  the step must also clear `vault-shamir-share-v1` and `vault-root-token-v1`
  (preserving `tillandsias-vm-uuid`) or the run is not a clean room — see
  order 804-ckst and §2·Windows below.

These wipes are acceptable on Tillandsias smoke hosts. For a non-smoke host,
set `TILLANDSIAS_DESTRUCTIVE_RESET_OK=0` before invoking this skill; the skill
must then file a blocker instead of resetting the substrate.

**`TILLANDSIAS_RESET_KEEP_MODELS=1`** lets this destruction spare the model
cache (`cache_root()/models`) on the operator's word — opt-in, per run, never
the default: the clean room stays clean unless this run asked otherwise (the
2026-09-13 reset ruling; operator, 2026-09-14: "let's add the keep models
flag to our resets"). Per platform: **Linux** — the podman reset and the
credential clearer never touch `~/.cache/tillandsias/models`, so the flag is
a documented no-op and the models survive regardless. **macOS** — honoured by
`scripts/e2e-step2-macos.sh` below, which names the spared directory in its
residue line. **Windows** — a no-op until 1182-2vaz moves the weights out of
the distro (they live at `/root/.cache/tillandsias/models` inside the vhdx
that `wsl --unregister` deletes) (operator ruling 2026-09-14; 1181-bkem).

## Credentials: the operator signs in, never you (2028-j4a7)

A reset in this run wipes the Vault, and the run needs credentials again
afterwards. **Never start a sign-in yourself.** That means no `tillandsias` or
tray with any `--*-login`/`--*-logout` flag, and no `gh auth login|refresh`. Never
read a device code or a sign-in URL from a log, and never relay one to the
operator. Instead, launch the published tray (or leave it running) and tell the
operator that the credential step is waiting for them. Record that step as
blocked/UNMEASURED until they have signed in from the tray. Read-only
`gh auth status` is fine. The Bash-tool hook refuses these flows
(`refused:bash-policy:no-credential-mutation`), and the rule is
`methodology/philosophy.yaml` `agents_never_sign_in`.

## 0. Preflight

Run from the Tillandsias repository root. **Detect the OS first**, then enforce
only that OS's guards.

**Every gate in this skill hangs off `${PIPESTATUS[0]}`.** On cachyos under
fish, `${PIPESTATUS[0]}` expanded to nothing and `install_exit` went blank —
a silent false pass, caught only because the operator noticed the empty
value (pirria, v56.9.12.2). Put the guard at the TOP OF EACH bash block, not
only here: a §0-only guard is the half a relayed recipe drops — the same
night, a block quoted into a chat message arrived without it and the reader
was told to add what the runbook already had (drill: plan/issues/fleet-restart-2026-09-12.md, §1 of the smoke is not a non-destructive binary install).

```bash
[ -n "${BASH_VERSION:-}" ] || { echo 'FAIL: run this block under bash — PIPESTATUS is a bash array and zsh/fish expand it empty'; exit 2; }
RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)"
LOG_DIR="target/build-install-smoke-e2e/$RUN_ID"
mkdir -p "$LOG_DIR"

OS="$(uname -s)"                      # Linux | Darwin | (MINGW*/MSYS* => treat as Windows)
case "$OS" in
  Linux)  HOST_BRANCH=linux-next  ; HOST_KIND=linux   ;;
  Darwin) HOST_BRANCH=osx-next    ; HOST_KIND=macos   ;;
  *)      HOST_BRANCH=windows-next; HOST_KIND=windows ;;   # PowerShell lanes below
esac
echo "host_kind=$HOST_KIND host_branch=$HOST_BRANCH" | tee "$LOG_DIR/00-host.txt"

# Common guards (all OSes):
test "$(pwd -P)" = "$(git rev-parse --show-toplevel)"
test "$(git branch --show-current)" = "$HOST_BRANCH"

git rev-parse HEAD       | tee "$LOG_DIR/00-commit.txt"
git status --short       | tee "$LOG_DIR/00-status.txt"
cat VERSION 2>/dev/null  | tee "$LOG_DIR/00-version.txt"
```

Do not switch branches automatically. A dirty checkout is a valid local build
target; record it and never modify, discard, or hide existing changes.

Per-OS build-script guard:

- **Linux**: `test -x ./build.sh`
- **macOS**: `test "$(uname -m)" = arm64 && test -x scripts/build-macos-tray.sh`
- **Windows** (PowerShell): `Test-Path scripts/build-windows-tray.ps1`

---

## 1. Build and install

### 1·Linux

```bash
[ -n "${BASH_VERSION:-}" ] || { echo 'FAIL: run this block under bash — PIPESTATUS is a bash array and zsh/fish expand it empty'; exit 2; }
TILLANDSIAS_SMOKE_LOCK_LOG="$LOG_DIR/00-smoke-lock.log" \
  "$(. scripts/plan-binary-probe.sh && resolve_plan_binary)" lock run --name build-install-smoke-e2e -- \
  ./build.sh --ci-full --install 2>&1 | tee "$LOG_DIR/01-build-install.log"
BUILD_RC=${PIPESTATUS[0]}
printf 'build_install_exit=%s\n' "$BUILD_RC" | tee "$LOG_DIR/01-build-install-exit.txt"
test "$BUILD_RC" -eq 0
hash -r
command -v tillandsias        | tee "$LOG_DIR/01-installed-path.txt"
test "${PIPESTATUS[0]}" -eq 0     # `| tee` returns TEE's status, not the probe's
tillandsias --version         | tee "$LOG_DIR/01-installed-version.txt"
test "${PIPESTATUS[0]}" -eq 0
```

> Those two `test` lines are not decoration (order 727-kmks). A pipeline's exit
> status is the LAST command's, so `command -v tillandsias | tee …` exits 0 even
> when nothing is installed — `tee` succeeded at writing an empty file. The
> build step three lines above already knew this and captured `${PIPESTATUS[0]}`;
> the two probes that prove the install actually landed did not, so a missing
> binary produced two empty evidence files and a green step.

### 1·macOS

```bash
[ -n "${BASH_VERSION:-}" ] || { echo 'FAIL: run this block under bash — PIPESTATUS is a bash array and zsh/fish expand it empty'; exit 2; }
scripts/build-macos-tray.sh 2>&1 | tee "$LOG_DIR/01-build-macos.log"
BUILD_RC=${PIPESTATUS[0]}
printf 'build_exit=%s\n' "$BUILD_RC" | tee "$LOG_DIR/01-build-exit.txt"
test "$BUILD_RC" -eq 0

# Success criteria (per /build-macos-tray §1):
TRAY_BIN=dist/Tillandsias.app/Contents/MacOS/tillandsias-tray
test -x "$TRAY_BIN"
test -f dist/SHA256SUMS
codesign --verify --deep --strict dist/Tillandsias.app 2>&1 | tee "$LOG_DIR/01-codesign.txt"
test "${PIPESTATUS[0]}" -eq 0     # a signature failure must not survive `| tee` (727-kmks)

# Install locally to ~/Applications (NEVER sudo /Applications in an unattended
# skill). Stop any running tray first, then atomic .new + mv replace.
INSTALL_DIR="$HOME/Applications"; mkdir -p "$INSTALL_DIR"
pkill -TERM -f 'Tillandsias.app/Contents/MacOS/tillandsias-tray' 2>/dev/null || true
sleep 2
pkill -KILL -f 'Tillandsias.app/Contents/MacOS/tillandsias-tray' 2>/dev/null || true
rm -rf "$INSTALL_DIR/Tillandsias.app.new"
cp -R dist/Tillandsias.app "$INSTALL_DIR/Tillandsias.app.new"
rm -rf "$INSTALL_DIR/Tillandsias.app.bak"
[[ -d "$INSTALL_DIR/Tillandsias.app" ]] && mv "$INSTALL_DIR/Tillandsias.app" "$INSTALL_DIR/Tillandsias.app.bak"
mv "$INSTALL_DIR/Tillandsias.app.new" "$INSTALL_DIR/Tillandsias.app"
INSTALLED_BIN="$INSTALL_DIR/Tillandsias.app/Contents/MacOS/tillandsias-tray"
"$INSTALLED_BIN" --version 2>&1 | tee "$LOG_DIR/01-installed-version.txt" || true

# FRESHNESS GATE: the installed binary embeds its git SHA in --version
# (build.rs). macOS resolves names/bundles loosely, so assert we are testing a
# HEAD build, not a stale artifact picked up from elsewhere.
EMB_SHA="$("$INSTALLED_BIN" --version | sed -E 's/.*git ([0-9a-f]+)(-dirty)?,.*/\1/')"
HEAD_SHA="$(git rev-parse --short HEAD)"
printf 'embedded=%s head=%s\n' "$EMB_SHA" "$HEAD_SHA" | tee "$LOG_DIR/01-freshness.txt"
test "$EMB_SHA" = "$HEAD_SHA"   # FAIL the run if the installed binary != HEAD
```

### 1·Windows (PowerShell)

```powershell
scripts/build-windows-tray.ps1 *>&1 | Tee-Object "$LOG_DIR/01-build-windows.log"
if ($LASTEXITCODE -ne 0) { throw "build-windows-tray.ps1 exited $LASTEXITCODE" }
# Install the freshly built tray per the repo's Windows install convention
# (scripts/install-windows.ps1 against the local dist artifact).
```

If the build, CI, install, path lookup, or version probe fails, **stop**. Do
not destroy the runtime substrate, because no valid local build was installed.

### The stop rule DISCRIMINATES — a red forge lane does not block destruction (order 808-zrzz)

**Step 1 already contains §4.** `./build.sh --ci-full --install` runs a
post-build litmus phase (`build.sh`, `_run_litmus_phase post-build e2e`), and
`litmus:opencode-prompt-e2e-shape` is `phase: post-build, size: e2e` — it
LAUNCHES A FORGE with the meta-orchestration prompt. So the forge lane this
runbook presents as a separate §4 has already executed inside §1. The four steps
below are not four independent things; §1 subsumes §4.

That subsumption is why the stop rule needed narrowing. Read literally, ANY §1
failure forbids §2 and §3 — so a forge lane that cannot push made the
**idempotence test unreachable**, and those are unrelated properties. A stale
mirror credential should not make it impossible to test that `tillandsias --init`
rebuilds a wiped stack. Measured twice on macuahuitl 2026-08-17: pre-build litmus
307 PASS / 0 FAIL, post-build 10 PASS / 1 FAIL, the single failure being the
forge lane. Everything the build gate is nominally for was green.

So:

| §1 failure | destroy the substrate? |
|---|---|
| build, CI (pre-build litmus), install, path lookup, version probe | **NO — stop.** No valid local build was installed; destroying leaves the host with nothing to re-provision from. |
| the post-build FORGE lane only | **YES — continue to §2/§3, and record it.** The build, the install and the version probe all succeeded; a binary capable of re-provisioning is on disk. |

**Why this is safe, stated so it can be argued with:** the stop rule exists to
prevent destroying a substrate that cannot be rebuilt. A forge-lane failure does
not threaten that — it reports that a live forge could not complete a prompt,
usually on upstream credentials, which says nothing about whether `--init`
rebuilds a wiped stack. The property the rule protects is "a valid local build
was installed", and that is exactly what the version probe above already
asserted.

**Record it, do not silently proceed:** note `forge_lane: FAIL (see §1 log)` in
the findings, and file the forge failure as its own packet. A run that continues
past a red forge lane must say so, or the next reader cannot tell a clean run
from a partial one.

**NOT DONE, deliberately (808-zrzz):** the forge litmus was NOT moved out of the
build gate. That was the packet's other option and it is a bigger change than it
looks — `--ci-full` is run by ordinary cycles, not only by this e2e, so moving
the lane into §4 would silently drop forge coverage from every non-e2e run. The
packet itself warns that the lane "is a real gate and the operator's cycles
depend on it". Narrowing the stop rule removes the harmful coupling without
removing anyone's coverage; moving the gate trades one problem for another and
should be an explicit fleet decision if anyone still wants it.
---

## 2. Destroy the runtime substrate (DESTRUCTIVE — see warning above)

Run the destructive step immediately without another confirmation.

If `TILLANDSIAS_DESTRUCTIVE_RESET_OK=0`, stop here, write a plan blocker, and
push it. Otherwise continue; on Linux the Podman reset is mandatory.

### 2·Linux — Podman reset

**Prefer `scripts/e2e-step2-linux.sh "$LOG_DIR"`**, which sequences reset →
capture → empty-store assert → clearer → cold-state probe → straggler probe
correctly. The inline block below had the 727-kmks defect one section after
naming it: `scripts/clear-vault-host-credentials.sh` used to run between the
reset pipeline and `RESET_RC=${PIPESTATUS[0]}`, so `RESET_RC` read the
CLEARER's exit status and a failed `podman system reset --force` read
`reset_exit=0` — fixed below by snapshotting the array as the VERY NEXT
command after the pipeline. If you run this by hand, keep that ordering
(`ps=("${PIPESTATUS[@]}")` immediately after the pipe, then index it) and run
the clearer only after `test "${ps[0]}" -eq 0`; any intervening command,
`a=$?` included, resets `PIPESTATUS` silently (drill: plan/issues/fleet-restart-2026-09-12.md, What the pipe-verdict fixture found — extends the coordinator's rule entry below, which named this fixture as its follow-up).

```bash
[ -n "${BASH_VERSION:-}" ] || { echo 'FAIL: run this block under bash — PIPESTATUS is a bash array and zsh/fish expand it empty'; exit 2; }
TILLANDSIAS_SMOKE_LOCK_LOG="$LOG_DIR/00-smoke-lock.log" \
  "$(. scripts/plan-binary-probe.sh && resolve_plan_binary)" lock run --name build-install-smoke-e2e -- \
  "$(. scripts/plan-binary-probe.sh && resolve_plan_binary)" script run scripts/lua/tillandsias-substrate-reset.lua -- --apply 2>&1 | tee "$LOG_DIR/02-reset.log"
RESET_RC=${PIPESTATUS[0]}; printf 'reset_exit=%s\n' "$RESET_RC" | tee "$LOG_DIR/02-reset-exit.txt"
test "$RESET_RC" -eq 0
  # ORDER 900-z3kv: the store is not the whole room. The reset reaches neither
  # the keychain items, the fallback_* files, nor the host vault-data directory,
  # so without this the next --init RECOVERS a months-old share instead of
  # re-initialising. scripts/e2e-step2-linux.sh calls the clearer for you; if you
  # run the reset by hand, run the clearer too or the room is not clean.
  scripts/clear-vault-host-credentials.sh
  # An empty Podman store is not a clean room (1149-vgn2): pirria's smoke
  # asserted 0 containers / 0 volumes / 0 images and reported cold while a
  # fallback_vault-shamir-share-v1 had survived every reset since 2026-09-01 —
  # the resync path was never exercised. Metadata only — never the secret.
  "$(. scripts/plan-binary-probe.sh && resolve_plan_binary)" script run scripts/lua/probe-credential-cold-state.lua 2>&1 | tee "$LOG_DIR/02-credential-state.txt" || true
# 2679-v7nr: no Tillandsias-owned object remains; toolboxes are kept by design.
"$(. scripts/plan-binary-probe.sh && resolve_plan_binary)" script run scripts/lua/tillandsias-substrate-reset.lua -- --verify 2>&1 | tee "$LOG_DIR/02-empty-store.txt"
test "${PIPESTATUS[0]}" -eq 0
# Order 386: teardown must leave zero straggling host processes.
"$(. scripts/plan-binary-probe.sh && resolve_plan_binary)" script run scripts/lua/container-teardown-straggler-probe.lua 2>&1 | tee "$LOG_DIR/02-straggler-probe.log"
test "${PIPESTATUS[0]}" -eq 0
```

(`scripts/e2e-step2-linux.sh` runs this same sequence including the probe.)

#### Teardown straggler guard (order 386)

The straggler probe asserts the operator invariant "tearing down containers
leaves no straggling host processes": after the full stack teardown it must
find **zero tray-parented Z-state (zombie) processes** and **zero orphaned
host-side terminal-launcher processes** (ptyxis/gnome-terminal/kgx/konsole/
xterm reparented to PID 1 or a dead parent). One line of output, exit 0
clean / 1 stragglers — the lane fails loud on any straggler. Terminal
windows opened INTO a container (`podman exec … ptyxis`, e.g. a `tools …
btop` session) are covered by the orphan half: their host-side launcher is a
child of the spawning process and is reaped by the order-385
`spawn_terminal_and_reap` helper when the tray spawned it; terminals the
OPERATOR opened by hand are operator-owned and only flagged if they orphan.

#### Opt-in fast-iteration mode (Linux only): selective reset

**Superseded by 2679-v7nr.** The default §2 wipe is now scoped to what Tillandsias
owns, so it already keeps the upstream base images; `scripts/selective-tillandsias-reset.sh`
now delegates to `scripts/lua/tillandsias-substrate-reset.lua`. The text below is history.

`podman system reset --force` also wipes the upstream base images pulled from
public registries (`registry.fedoraproject.org/fedora-minimal:44`,
`docker.io/library/alpine:3.20`, `docker.io/hashicorp/vault:1.18`,
`docker.io/library/caddy:2-alpine`), forcing a full re-pull on every iteration
even though those bases rarely change and the thing actually under test is
always the `localhost/tillandsias-*` layer
(`plan/issues/forge-image-creation-vs-firstrun-split-research-2026-07-04.md`,
order 222). When `TILLANDSIAS_SMOKE_RESET_MODE=selective` is set, use
`scripts/selective-tillandsias-reset.sh` instead of `podman system reset
--force` for gate 2 — it wipes every container, volume, secret, and
`localhost/tillandsias-*` image but preserves the allowlisted upstream bases:

```bash
[ -n "${BASH_VERSION:-}" ] || { echo 'FAIL: run this block under bash — PIPESTATUS is a bash array and zsh/fish expand it empty'; exit 2; }
TILLANDSIAS_SMOKE_LOCK_LOG="$LOG_DIR/00-smoke-lock.log" \
  "$(. scripts/plan-binary-probe.sh && resolve_plan_binary)" lock run --name build-install-smoke-e2e -- \
  scripts/selective-tillandsias-reset.sh 2>&1 | tee "$LOG_DIR/02-reset.log"
RESET_RC=${PIPESTATUS[0]}; printf 'reset_exit=%s\n' "$RESET_RC" | tee "$LOG_DIR/02-reset-exit.txt"
test "$RESET_RC" -eq 0
```

This is an **iteration-speed opt-in only** — it does NOT replace the full
`podman system reset --force` gate for release-acceptance runs. Default
behavior (no env var set) is unchanged: the full destructive reset above.

### 2·macOS — destroy the Virtualization.framework VM

```bash
scripts/e2e-step2-macos.sh "$LOG_DIR"
test ! -e "$HOME/Library/Application Support/tillandsias"   # the whole VM state dir (rootfs.img lives at its top level) must be gone
```

> The macOS substrate is a single VFR-hosted VM, not a container store. There
> is no `podman`/`apple container` daemon to reset — the entire VM lives in
> `~/Library/Application Support/tillandsias/` (`rootfs.img`, `rootfs.qcow2`,
> `nvram.bin`, `cidata.iso` at the top level) plus any downloaded rootfs in
> `~/Library/Caches/tillandsias/`. Removing both directories is the full,
> irreversible destruction of the "MacosContainer".

### 2·Windows (PowerShell) — unregister the WSL2 distro

```powershell
# Mirrors scripts/install-windows.ps1 -Purge (the canonical destructive path).
& wsl --terminate tillandsias 2>$null   # NOT --shutdown: that stops every distro,
#   including tillandsias-build, this host's Linux-artifact lane (order 802-bajv).
#   --unregister only needs the TARGET distro stopped.
& wsl --unregister tillandsias *>&1 | Tee-Object "$LOG_DIR/02-wsl-unregister.log"
# Tolerate "no distro" — that just means it was already clean.
$registered = (& wsl --list --quiet 2>$null) -contains 'tillandsias'
if ($registered) { throw "WSL distro 'tillandsias' still registered after --unregister" }
# Also clear the cached downloaded rootfs so re-provision is truly cold.

# CREDENTIAL MANAGER IS PART OF THE CLEAN ROOM (order 804-ckst). Wiping the
# distro and the cache does NOT touch the host credential store the tray
# treats as authoritative, so without this the run silently carries the
# previous install's vault identity forward — and then reproduces 803-49re
# on purpose, forty minutes later, on the first real GitHub login.
# 'tillandsias-vm-uuid' is deliberately PRESERVED: it anchors the
# INSTALLATION, not the guest.
foreach ($cred in @('vault-shamir-share-v1', 'vault-root-token-v1')) {
    $listed = & cmdkey.exe /list:$cred 2>$null
    if ($listed -match [regex]::Escape($cred)) { & cmdkey.exe /delete:$cred > $null 2>&1 }
}
$stillThere = @('vault-shamir-share-v1', 'vault-root-token-v1') | Where-Object {
    (& cmdkey.exe /list:$_ 2>$null) -match [regex]::Escape($_)
}
if ($stillThere) { throw "host vault credentials survived the reset: $($stillThere -join ', ')" }
```

Any residue (a listed container/volume/image on Linux, a surviving `rootfs.img`
on macOS, or a still-registered distro on Windows) **fails the destruction
gate**.

---

## 3. Re-provision from a pristine substrate

### 3·Linux

```bash
[ -n "${BASH_VERSION:-}" ] || { echo 'FAIL: run this block under bash — PIPESTATUS is a bash array and zsh/fish expand it empty'; exit 2; }
TILLANDSIAS_SMOKE_LOCK_LOG="$LOG_DIR/00-smoke-lock.log" \
  "$(. scripts/plan-binary-probe.sh && resolve_plan_binary)" lock run --name build-install-smoke-e2e -- \
  tillandsias --init --debug 2>&1 | tee "$LOG_DIR/03-init.log"
INIT_RC=${PIPESTATUS[0]}; printf 'init_exit=%s\n' "$INIT_RC" | tee "$LOG_DIR/03-init-exit.txt"
test "$INIT_RC" -eq 0
```

Inspect for panics, build failures, exited containers, Vault init/unseal
errors, unexpected registry pulls, and enclave-health failures.

### 3·macOS

> **A 300 s `wait_phase_ready` timeout on macOS is answered FIRST by
> `/var/log/tillandsias-provision-marker` inside the guest** (1055-e8ie). Read
> it with
> `…/tillandsias-tray --exec-guest 'cat /var/log/tillandsias-provision-marker'`.
> It says in one file whether the cloud-init provisioning script COMPLETED,
> and if not, the exact line it died on plus `systemctl --failed` and
> `systemctl status` for the headless units at that moment.
>
> WHY THIS IS THE FIRST THING TO READ, not the last: the guest boots fine,
> networks, reaches a login prompt and installs its binary while failing to
> provision — because the script is `set -euo pipefail` and cloud-init does
> NOT surface a user-script failure, so `cloud-init status` still reports
> `done, errors: []`. Measured 2026-09-05: the script aborted at its
> `systemctl start` of the headless units, and the readiness-service start on
> the VERY NEXT LINE never ran, so the guest could not report Ready. Nothing
> anywhere said so. Four hypotheses were spent before the marker existed;
> reading it now costs one command.

```bash
[ -n "${BASH_VERSION:-}" ] || { echo 'FAIL: run this block under bash — PIPESTATUS is a bash array and zsh/fish expand it empty'; exit 2; }
# Cold provision: re-downloads the Fedora cloud rootfs and re-materializes the
# ext4 VM disk from nothing (this is the highest-signal step — it exercises the
# whole materialize → boot → vsock-handshake cold path). Streams JSON phases.
INSTALLED_BIN="$HOME/Applications/Tillandsias.app/Contents/MacOS/tillandsias-tray"
"$INSTALLED_BIN" --provision 2>&1 | tee "$LOG_DIR/03-provision.log"
PROV_RC=${PIPESTATUS[0]}; printf 'provision_exit=%s\n' "$PROV_RC" | tee "$LOG_DIR/03-provision-exit.txt"
test "$PROV_RC" -eq 0

# Post-provision health: the VM disk must exist again, and --diagnose --json
# must report a stable schema (per litmus:macos-tray-diagnose-cli-surface).
# NOTE: the disk is written at the top level of the state dir, not a vm/ subdir
# (provision_main writes ~/Library/Application Support/tillandsias/rootfs.img).
test -f "$HOME/Library/Application Support/tillandsias/rootfs.img"
"$INSTALLED_BIN" --diagnose --json 2>&1 | tee "$LOG_DIR/03-diagnose.json"
DIAG_RC=${PIPESTATUS[0]}; printf 'diagnose_exit=%s\n' "$DIAG_RC" | tee "$LOG_DIR/03-diagnose-exit.txt"
# exit 0=provisioned, 2=degraded are acceptable here; exit 1=hard failure is a finding.
test "$DIAG_RC" -ne 1
```

Inspect `03-provision.log` for: download/SHA-verify failures against the
manifest, ext4 materialization errors, `VZVirtualMachineConfiguration.validate`
failures (missing `com.apple.security.virtualization` entitlement), boot
hangs, or vsock control-wire handshake errors / `wire_version mismatch`.

### 3·Windows (PowerShell)

```powershell
# Cold launch re-imports the WSL2 distro from the bundled rootfs. Use the
# tray's provision/diagnose surface to confirm the distro boots and the vsock
# control wire comes up.
```

If re-provision is not healthy on any OS, **stop** — do not launch the forge;
record where and why it halted.

---

## 4. Run continuous enhancement in the build forge — **Linux only**

> **This step has ALREADY RUN once, inside §1** (order 808-zrzz).
> `./build.sh --ci-full --install` executes `litmus:opencode-prompt-e2e-shape`
> in its post-build phase, which launches a forge with the same prompt. Running
> §4 here exercises the forge against the RE-PROVISIONED substrate, which is a
> different and stronger claim than §1's run against the pre-existing one — that
> is why it is still worth doing. But do not report them as two independent
> passes, and do not read a §1 forge failure as "§4 has not been attempted".

The `--opencode` forge lane is Linux/Podman today. **On macOS and Windows this
step is N/A** — record it as `forge: n/a (linux-only lane)` and skip to
findings.

### 4·Linux

```bash
[ -n "${BASH_VERSION:-}" ] || { echo 'FAIL: run this block under bash — PIPESTATUS is a bash array and zsh/fish expand it empty'; exit 2; }
# 1941-smkp: ONE short agent turn, never the /meta-orchestration loop on the
# shared hosted free tier (a full loop is 100+ requests; 2026-11-01 ended in a
# 429 with Retry-After 78443). The token is spelled out so the prompt text
# cannot satisfy the grep.
SMOKE_PROMPT='Smoke check, one turn only. Run `bash scripts/check-credential-channel.sh` in the checkout and show its last line. Then reply with the word SMOKE-AGENT, a hyphen, and the word OK, as plain text with no spaces, alone on its own line. That word only reports that you answered: print it whatever the check said. Load no skill and do nothing else.'
TILLANDSIAS_SMOKE_LOCK_LOG="$LOG_DIR/00-smoke-lock.log" \
  "$(. scripts/plan-binary-probe.sh && resolve_plan_binary)" lock run --name build-install-smoke-e2e -- \
  env TILLANDSIAS_NO_TRAY=1 tillandsias --cloud 8007342/tillandsias --opencode \
  --prompt "$SMOKE_PROMPT" 2>&1 \
  | tee "$LOG_DIR/04-meta-orchestration.log"
FORGE_RC=${PIPESTATUS[0]}; printf 'forge_exit=%s\n' "$FORGE_RC" | tee "$LOG_DIR/04-forge-exit.txt"
test "$FORGE_RC" -eq 0
grep -Eq '^[[:space:]]*SMOKE-AGENT-OK[[:space:]]*$' "$LOG_DIR/04-meta-orchestration.log"
```

The agent runs one turn and exits. It no longer runs a cycle, so it files and
pushes nothing; the smoke's findings are yours to file.


### 4·Linux — choosing the harness (order 404)

Two harnesses can run this lane non-interactively, and they are scored
IDENTICALLY on purpose: same rate-limit class, same `MO-SMOKE: PASS|FAIL`
verdict grammar, same de-escalation rule.

| harness | launcher | full-mode attestation |
|---|---|---|
| OpenCode | `scripts/litmus-opencode-e2e-launch.sh` | asserts the `MO-FULL` terminal marker (order 614-2gqx) |
| Codex | `scripts/litmus-codex-e2e-launch.sh` | NOT asserted — that surface is order 614-2gqx's scope for this lane |

**They share one budget, not two.** Both resolve full-vs-smoke through
`scripts/lib-e2e-mode.sh` against the same `full-meta` limiter class, so a Codex
full run consumes the same 4h allowance an OpenCode one would. Running both
back to back does not buy two full cycles; the second will resolve to smoke.
That is deliberate — the 2026-07-11 directive caps provider spend per host, not
per harness.

**How the two are compared.** Because the verdict grammar is identical, a Codex
smoke run and an OpenCode smoke run are directly comparable: both exit 0 only
with `MO-SMOKE: PASS` in their log, and both report `FORGE_EXIT=126` when a run
exits 0 WITHOUT the verdict — the case where a provider returns cleanly between
tool calls having done nothing. Divergence between the two harnesses on the same
prompt is therefore a finding about the harness, not about the scoring, and
belongs in `codex-opencode-smoke-divergence-comparison`.

Each lane writes its own evidence (`/tmp/codex-e2e-*` vs `/tmp/opencode-e2e-*`)
so one run never overwrites the other's log or mode file.

Parity is pinned by `litmus:codex-e2e-launch-parity`, which fails if the lanes
drift apart — including if the shared decision is ever copied instead of
sourced.

Prefer OpenCode when the run needs full-mode attestation. Either is valid for a
smoke run; record which one you used in the findings.
---

## Findings and report

Report the commit tested, installed version, evidence directory (`$LOG_DIR`),
host kind, and the result of every reached gate. On failure, include the
failing command, exit code, and the smallest useful log excerpt.

**Report the §2 credential-cold-state probe verdict beside the empty-store
result.** An empty Podman store is not a clean room: pirria's smoke asserted
0 containers / 0 volumes / 0 images and reported cold while a
`fallback_vault-shamir-share-v1` had survived every reset since 2026-09-01 —
the resync path was never exercised, and that run was a leg under the
v56.9.12.2 stable promotion. The reset reaches neither the keychain item, the
fallback_* share, nor the host vault-data directory, and none of that is
visible to the empty-store assertion. State the verdict — cold/warm and WHICH
location produced it — from `$LOG_DIR/02-credential-state.txt` (drill: plan/issues/fleet-restart-2026-09-12.md, pirria's stable smoke of v56.9.12.2: PASS §0-§5).

For each distinct product issue, **de-duplicate** against `plan/issues/` and
file a ready work packet using the repository's smoke-report conventions:

- `discovered_by: /build-install-and-smoke-test-e2e (<host_kind>)`
- cite evidence from `$LOG_DIR/*` with line numbers,
- redact secrets (never paste tokens or unredacted push URLs),
- one issue per packet, always include a repro.

A clean run still gets a one-line PASS entry recording the tested commit, so
the convergence record shows the build was exercised on this host.

**Branch routing** (per CLAUDE.md canon §2 — findings live under `plan/`):

- Commit findings/ledger files to the **host branch**: `linux-next` on Linux,
  `osx-next` on macOS, `windows-next` on Windows.
- **Never** push directly to `main`, open a release PR, or `--force`.
- Do **not** implement product fixes during this skill — fixes are the job of
  `/advance-work-from-plan` workers claiming the packets you file.
- Before a successful exit, commit and push the PASS/finding report. Do not
  leave a local-only smoke result.

## Guardrails

- **Never** skip the destruction step (§2) on a Tillandsias smoke host because
  it wipes Podman/WSL/VM state. The wipe is the test precondition. The only
  supported opt-out is `TILLANDSIAS_DESTRUCTIVE_RESET_OK=0`, which must produce
  a pushed plan blocker instead of a partial smoke.
- **Debug failures THROUGH the idiomatic layers only** — control wire,
  `--diagnose`, ExecOneShot, PTY attach (+`TILLANDSIAS_PTY_DEBUG` tee). No ssh
  into the guest, no root shells, no debug keys, no host-mounted guest disks —
  a forensic need the layer cannot meet is a product gap to FILE (packet
  extending the layer), never a license to side-step. Canonical:
  `methodology/multi-host-development.yaml` `idiomatic_layers_for_agents`
  (The Tlatoāni, 2026-07-10, order 271).
- **Never** substitute a published-release binary for the local build — this
  skill tests the *locally built* tray (use `/smoke-curl-install-and-test-e2e`
  to test a published release instead).
- **macOS**: never `sudo` the install (use `~/Applications`, not
  `/Applications`); never kill a tray PID you did not spawn except in the §1/§2
  best-effort `pkill` that the install/destroy replace genuinely requires.
- **macOS freshness**: assert the installed binary's `--version` git SHA equals
  `git rev-parse --short HEAD` (§1·macOS gate). macOS resolves bundles/names
  loosely; without this you can silently test a stale artifact.
- **This skill does NOT validate the interaction surface.** A macOS/Windows PASS
  here means build + install + destroy + re-provision + `--diagnose` succeeded —
  it does NOT exercise the live vsock control wire, menu UX, PTY attach, project
  enumeration, or icon rendering (only reachable from a running tray a user
  clicks). A green run is **not** release acceptance. The mandatory gate for
  macOS release acceptance is the **user-attended m8 smoke** (see
  `plan/issues/macos-m8-interactive-smoke-failures-2026-06-16.md`). Do not report
  this skill's PASS as "the tray works".
- Findings are intake, not authority — durable conclusions still land in
  `openspec/specs/`, `methodology/`, or cheatsheets via the normal flow.
