# Smoke e2e findings — v56.12.6.1 — linux (memo), destructive weekly run

- run_start: 2026-12-07T18:37:29Z
- evidence_dir: target/smoke-e2e on memo (previous run archived under _archived-20261207t183728z/)
- forge_lane_outcome: cold-host guard stop (EXPECTED PASS) — enclave came up, lane stopped at `blocked:upstream-no-credential`, agent answered SMOKE-AGENT-OK; nothing claimed, filed or committed; no MO-FULL marker
- signature_verification: cosign:verified:1/1

Verdict: partial:credential-unmeasured. Every step was green; the credential step
is UNMEASURED because §2 wiped the Vault and the operator has not signed in from the
tray yet. NOT attested: the run was asked to attest only `pass`, and a partial
would sit on top of the 2026-12-06 in-place `pass` ref for 063122f5b.

Authorization: operator confirmed this destructive run on memo on 2026-12-07,
including `podman system reset --force` (memo is an operator workstation).

## Steps

| step | result |
|---|---|
| §0 pre-flight | sibling heads main 063122f5b, linux-next ff5fb8cc0, windows-next c05f38de3, osx-next bc52ea702; credential probe warm before reset; **no README ledger row** (2679-pt2a) |
| §1 install | `gh release download` asset sha256 b89674b0…7832 equals SHA256SUMS (both non-empty); install_exit=0 (second attempt; first was 127 from the skill's removed wrapper, 2679-x7hi); `Tillandsias v56.12.6.1`; installed binary byte-identical to asset |
| §1s signature | cosign v3.0.2 in a container: `Verified OK` (v2.4.1 cannot read the v0.3 bundle) |
| §2 reset | reset_exit=0; clearer `ok:clear-vault-credentials` (shares cleared, installation-uuid kept); store empty; vault-data dir absent; probe `ok:credential-state:cold` |
| §3 init | init_exit=0 in ~7 min; vault initialized=true sealed=false; 33 localhost/ images, none predating run_start |
| §3b shutdown | tillandsias-vault elapsed=0s grace=10s exit=0 |
| §4 lane | opencode_exit=0; agent_turn=answered; guard `blocked:upstream-no-credential`; capture `eproto=no`; no agent-watch verdict; one note-level defect (2679-ksdq) |
| §4b egress | proxy alive alongside the lane (6 containers incl. forge, inference) |
| §4c health | vault/proxy/router up; sealed=false; version v56.12.6.1 |

`head_matches_origin=no` in 04a residue is benign: origin/linux-next advanced
during the run (HEAD ff5fb8cc0 is its ancestor) and the tree was clean.

## Ledger claims

No README row exists for v56.12.6.1, so there are no claims to account for.

### Work Packet: smoke-finding/no-ledger-row-v56.12.6.1

- id: `2679-pt2a`
- owner_host: any
- capability_tags: [release, docs]
- status: ready
- discovered_by: `/smoke-curl-install-and-test-e2e` on release `v56.12.6.1`
- evidence:
  - `target/smoke-e2e/00-ledger-row.txt` — `NO LEDGER ROW for v56.12.6.1`; the newest README row on linux-next and on main is v56.12.5.1, yet v56.12.6.1 is published and non-prerelease (promoted).
- repro: `grep -n '^| v56.12.6.1' README.md` on origin/main or origin/linux-next
- next_action: >
    Add the v56.12.6.1 row (tag 063122f5b) to the README ledger, and check why the
    release/promotion skill's append step did not run for it.
- events:
  - type: discovered
    ts: `2026-12-07T18:38:00Z`
    agent_id: `claude-opus-5.5`
    host: linux

### Work Packet: smoke-finding/smoke-skill-calls-removed-with-smoke-lock

- id: `2679-x7hi`
- owner_host: any
- capability_tags: [testing, release, docs]
- status: ready
- discovered_by: `/smoke-curl-install-and-test-e2e` on release `v56.12.6.1`
- evidence:
  - `target/smoke-e2e/01a-install-attempt1-no-lock-wrapper.log` — `scripts/with-smoke-lock.sh: No such file or directory`, install_exit=127
  - 6c7a8bd62 (2115-jkdv) replaced the script with `tillandsias-plan lock run` and says the three e2e skills call it, but `skills/smoke-curl-install-and-test-e2e/SKILL.md` §1–§4 still spell `scripts/with-smoke-lock.sh` and `TILLANDSIAS_SMOKE_LOCK_LOG`.
  - §1s says "cosign:<pinned tag>" without naming one; cosign v2.4.1 fails with `bundle does not contain cert for verification` on the v0.3 bundle, and v3.0.2 verifies.
- repro: follow §1's Linux block verbatim on a linux-next checkout.
- next_action: >
    Replace every `TILLANDSIAS_SMOKE_LOCK_LOG=… scripts/with-smoke-lock.sh --name X --`
    with `tillandsias-plan lock run --name X --log <file> --` in the smoke skill, pin
    a cosign v3 image tag in §1s, and add a litmus that the skill names no missing script.
- events:
  - type: discovered
    ts: `2026-12-07T18:40:00Z`
    agent_id: `claude-opus-5.5`
    host: linux

### Work Packet: smoke-finding/forge-cloud-agents-tmp-write-refused

- id: `2679-ksdq`
- owner_host: linux
- capability_tags: [forge, opencode, lua]
- status: ready
- discovered_by: `/smoke-curl-install-and-test-e2e` on release `v56.12.6.1`
- evidence:
  - `target/smoke-e2e/04-opencode.log:28` — `note:cloud-agents:not-added (refused:cloud-agents:error:runtime error: fs.write: refused — path '/home/forge/.cache/tillandsias-project/tmp/opencode-router-cloud.txt' is outside the repository root (or is the root itself))`
  - second regime, macuahuitl-fedora forge (same release, relayed by the coordinator 2026-12-07): `refused:cloud-agents:error:runtime error: fs.write: refused — path '/home/forge/.cache/tillandsias-project/tmp/opencode-router-cloud.txt' is outside the repository root`
- repro: `tillandsias --cloud 8007342/tillandsias --opencode` on a fresh Linux enclave; read the forge banner notes.
- next_action: >
    The cloud-agents step writes its scratch file through the repo-rooted Lua fs.write
    sandbox, so the cloud agents (#1828) are never added in the forge. Write under an
    allowed root (or allow the project tmp cache), and add a forge test that the note
    reads `added`.
- events:
  - type: discovered
    ts: `2026-12-07T18:55:00Z`
    agent_id: `claude-opus-5.5`
    host: linux

### Work Packet: smoke-finding/destructive-smoke-wipes-host-dev-toolbox

- id: `2679-v7nr`
- priority: p1
- owner_host: linux
- capability_tags: [smoke, podman, skills]
- status: completed
- closed_at: "2026-12-07T21:00:00Z"
- closure_evidence: 57f1b2136 (scripts/lua/tillandsias-substrate-reset.lua; litmus:smoke-reset-spares-toolbox 6/6)
- discovered_by: `/smoke-curl-install-and-test-e2e` on release `v56.12.6.1`
- evidence:
  - `target/smoke-e2e/00-podman-ps-pre.txt` lists `tillandsias-builder` (the host's cargo toolbox, up 5 days) before §2; after §2 it is gone and `toolbox run -c tillandsias-builder` has no container.
  - §2 runs `podman system reset --force`, which wipes the user's whole rootless store: every container and image, the toolboxes included, not only Tillandsias' substrate.
- repro: on a Silverblue host with any toolbox, run §2 of the skill; `toolbox list` is empty afterwards.
- next_action: >
    The destructive smoke must wipe Tillandsias' substrate, not the host's dev environment.
    Scope §2 to Tillandsias' own podman store (per the operator ruling): remove only
    containers, images, volumes, networks and secrets that Tillandsias owns (by its label or
    name prefix, or a dedicated store root), and leave toolbox containers (label
    com.github.containers.toolbox) untouched. Add a litmus that a labelled toolbox survives §2.
- events:
  - 2026-12-07T21:00:00Z completed (linux): §2 now runs `scripts/lua/tillandsias-substrate-reset.lua --apply` (owned objects only; toolbox-labelled containers and their images kept) and asserts `--verify`; both smoke skills, e2e-step2-linux.sh and selective-tillandsias-reset.sh call it. Live dry-run on memo kept tillandsias-builder and planned 50 owned objects. Memo-only row, not a ledger packet (order 2679 is also 2679-uemx), so it is closed here.
