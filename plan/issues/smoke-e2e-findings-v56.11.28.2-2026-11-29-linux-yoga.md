# Smoke e2e findings — v56.11.28.2 — 2026-11-29 — linux — yoga

- run_start: 2026-11-29T07:10:06Z (target/smoke-e2e/00-run-start.txt on yoga)
- evidence_dir: target/smoke-e2e   (previous rounds archived under _archived-<ts>/)
- forge_lane_outcome: cold-host guard stop (EXPECTED PASS). The lane brought the enclave up and stopped at the Credential Channel Guard with `blocked:upstream-no-credential`. agent_turn=answered. There is no `MO-FULL: COMPLETE` marker, and its absence is correct.
- signature_verification: cosign:verified:1/1
- credential_step: partial:credential-unmeasured

## Run 2026-11-29T07:10Z→07:29Z — **PASS** (tag v56.11.28.2, platform linux, host yoga-silverblue, regime linux-x86_64)

PASS v56.11.28.2 linux: init clean, and the forge lane stopped at the credential guard as expected.
Credential step: partial:credential-unmeasured. The §2 reset wiped the Vault, and the operator has not yet signed in from the tray.

| step | result |
|---|---|
| §1s signature | cosign:verified:1/1. cosign v3.1.6 (checksum-checked) ran in the builder toolbox |
| §1 curl-install | install_exit=0; `tillandsias --version` = `Tillandsias v56.11.28.2`. Installed sha256 `635db99ab71ecf415a2d2ff012156472be27ca435534adf47dbc12d238b5f703` matches the SHA256SUMS line |
| §2 reset | reset_exit=0, clear_exit=0, empty store, vault-data dir absent, probe `credential-cold` |
| §3 init | init_exit=0 from pristine (~7 min) |
| §3b shutdown | tillandsias-vault elapsed=1s grace=10s exit=0. The only flag is a non-Tillandsias `ollama` container (no inspect after a --rm stop), which is not a finding |
| §4 lane | opencode_exit=0, `blocked:upstream-no-credential`, SMOKE-AGENT-OK alone on a line |
| §4b egress | tillandsias-proxy alive alongside the lane |
| §4c health | vault `"sealed":false` |
| stale evidence | 0 files older than run_start |
| §5a attest | `ok:attest-smoke:linux:61f9ca51aad5dd1b8c537c3c7bf7836685303500:partial:credential-unmeasured`; ref ac7e0c99 on origin |
| §5b record | `smoke linux v56.11.28.2 partial:credential-unmeasured regime=linux:linux-x86_64`, on trunk at 7edb88d1f |

`git_status_empty=no` in 04a-cold-host-residue.txt names two plan fragments this host had already pushed, still untracked in the main checkout. The lane left nothing behind.

## Two earlier rounds on this tag are VOID (archived, not cited)

1. **2026-11-29 ~06:49Z.** The host rebooted for an OS upgrade during §3 init. §1/§1s/§2 had passed. Archived under `_archived-20261129t070858z`.
2. **07:09Z.** §1s reported `cosign:FAILED`. The cause was the wrapper, not the signature: the void round's reset had deleted the builder toolbox, `toolbox run` failed, and the wrapper read that failure as a bad signature. The wrapper now reports `cosign:could-not-run:no-builder-toolbox` instead. The same artifact verified in rounds 1 and 3. Archived under `_archived-20261129t071006z`.

## Ledger claims

NO LEDGER ROW for v56.11.28.2 in README.md. The coordinator adds rows at promotion, as for v56.11.28.1.

## Findings

None new against the release. The cosign-in-toolbox gap (no passwordless sudo) and the missing ledger row carry over from the v56.11.28.1 report.
