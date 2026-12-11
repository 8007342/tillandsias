# Smoke e2e findings: v56.11.30.1, linux (memo)

- run_start: 2026-12-01T00:54:24Z
- evidence_dir: target/smoke-e2e   (previous runs archived under _archived-<ts>/)
- forge_lane_outcome: cold-host guard stop (EXPECTED PASS). The lane brought the enclave up and stopped at the Credential Channel Guard. The agent answered SMOKE-AGENT-OK. Nothing was claimed or committed, the tree is pristine, HEAD == origin/linux-next, and no MO-FULL marker was emitted.
- signature_verification: cosign:verified:1/1

Verdict: **partial:credential-unmeasured**. Every step was green; the operator has not signed in from the tray since the reset.
Attested: `ok:attest-smoke:linux:19e525607bf8fed1d43dcd07d04398607862b8ee:partial:credential-unmeasured`.
Smoke record pushed to linux-next at 7c5f0a64f.

Host: memo, Fedora Silverblue (kernel 7.3.6-300.fc45), Ryzen 9 8945HS, 59 GiB RAM, Radeon 780M, RyzenAI-npu1 (amdxdna).
This is the first smoke on this host class. It is an operator workstation; the operator's authorisation is quoted verbatim in `00-authorisation.txt`.

## Steps

| step | result |
|---|---|
| §1 install | install_exit=0; `tillandsias --version` = v56.11.30.1 |
| §1s signature | verified with the cosign container image (the host has no cosign); asset sha256 `6ca08d5f…` equals the installed binary. The first attempt could not run (the container could not read a 0700 mktemp dir); it was retried on the same downloaded asset |
| §2 reset | reset_exit=0, clear_exit=0; store empty; vault-data dir absent; `ok:credential-state:cold` |
| §3 init | init_exit=0; 0 panics or `Error:` lines; 33 `localhost/` images rebuilt; vault healthy |
| §3b shutdown | tillandsias-vault elapsed=0s grace=10s exit=0. 0 unclean |
| §4 forge lane | opencode_exit=0, agent_turn=answered, guard stop. The proxy was alive alongside the lane (§4b) |
| §4c health | vault, proxy and router Up and healthy; `"sealed":false` |
| §4 lane capture (2027-e2cf, new) | **could-not-run:smoke-lane-capture:no-proxy-ip**. See the finding below |

## Ledger claims

- **NOT CHECKED**: README.md has no ledger row for v56.11.30.1 on main or linux-next, so there are no per-release claims to account for. Finding below.

### Work Packet: smoke-finding/lane-capture-reads-proxy-ip-before-lane-starts

- id: `smoke-finding/lane-capture-reads-proxy-ip-before-lane-starts`
- owner_host: linux
- capability_tags: [lua, smoke, testing]
- status: ready
- discovered_by: `/smoke-curl-install-and-test-e2e` on release `v56.11.30.1`
- evidence:
  - `target/smoke-e2e/04c-lane-capture.log:1`: `could-not-run:smoke-lane-capture:no-proxy-ip`
  - `scripts/lua/smoke-lane-capture.lua:44-48` inspects tillandsias-proxy ONCE at start and exits if it has no enclave IP.
  - The skill's §4 starts the capture in the background immediately before the lane. After §3b stops every container, the proxy does not exist until the lane brings it up, so every run that follows the runbook in order exits the capture at t=0. On this run, §4b's 10 s poll saw the proxy alive alongside the lane.
- repro: on a host after §3b (no running proxy), start `tillandsias-plan script run scripts/lua/smoke-lane-capture.lua -- --out <dir>`, then start the lane.
- next_action: >
    Wait for the proxy's enclave IP, bounded by the lane's lifetime (poll until it appears, or give up when no lane container
    has appeared within N s), instead of a single inspect. Exit criterion: a fixture where the proxy appears 20 s after the
    capture starts yields a capture, not no-proxy-ip. That fixture fails on today's script.
- events:
  - type: discovered
    ts: `2026-12-01T01:12:35Z`
    agent_id: `memo`
    host: linux

### Work Packet: smoke-finding/no-readme-ledger-row-v56-11-30-1

- id: `smoke-finding/no-readme-ledger-row-v56-11-30-1`
- owner_host: linux
- capability_tags: [release, docs]
- status: ready
- discovered_by: `/smoke-curl-install-and-test-e2e` on release `v56.11.30.1`
- evidence:
  - `target/smoke-e2e/00-ledger-row.txt`: `NO LEDGER ROW for v56.11.30.1 (README.md on main and linux-next)`. The newest row on main is v56.11.23.1.
- repro: `git show origin/main:README.md | grep '^| v56.11.30.1'` prints nothing.
- next_action: >
    Append the release's row (the merge-to-main-and-release append step), or record why this release has none.
- events:
  - type: discovered
    ts: `2026-12-01T01:12:35Z`
    agent_id: `memo`
    host: linux
