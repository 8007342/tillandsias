# Smoke e2e findings — v56.11.30.1, linux (yoga, Silverblue, immutable)

- verdict: **PASS**
- tag: v56.11.30.1, rc commit 19e525607bf8fed1d43dcd07d04398607862b8ee, channel daily
- asset: tillandsias-linux-x86_64 sha256 6ca08d5f343abf344d1a0ee00dad7fd374506f2cc23efba3111de807c0fd2c75 (matches the release SHA256SUMS)
- run: 2026-12-01 00:56:01Z..01:17:29Z, evidence target/smoke-e2e on yoga
- wipe: operator-approved for this run, including their own ollama container and volume ("Wipe everything", 2026-11-30)
- requested by: macuahuitl-fedora (coordinator)

## Steps

| step | result |
|---|---|
| §1s signature | `cosign:verified:1/1` (in the builder toolbox) |
| §1 curl-install | install_exit=0; `tillandsias --version` = `Tillandsias v56.11.30.1` |
| §2 reset + credential clear | reset_exit=0; `ok:clear-vault-credentials: keychain:vault-shamir-share-v1 keychain:vault-root-token-v1 dir:vault-data (preserved: keychain:installation-uuid-v1)`; vault-data dir gone |
| §3 init from pristine | init_exit=0 |
| §3b shutdown | tillandsias-vault stopped cleanly (exit 0). The one flagged line is `ollama` (exit and oom empty): the operator's own `ollama-vulkan.service` user unit recreates it after the reset. Not a tillandsias finding (same as v56.11.29.1). |
| §4 forge lane | **PASS**: opencode_exit=0, agent_turn=answered (`SMOKE-AGENT-OK`); the lane ran the credential guard and stopped at `blocked:upstream-no-credential` (the expected cold-host outcome) |
| §4b egress | tillandsias-proxy alive alongside the lane |
| §4c health | vault unsealed; no stale evidence files |
| §0.2b ledger row | `NO LEDGER ROW for v56.11.30.1` (rows are added at promotion, as before) |

## Finding 1: the lane capture (#1777) could not run in the smoke (2027-e2cf)

The capture wired into §4 answered `could-not-run:smoke-lane-capture:no-proxy-ip`. It inspected
tillandsias-proxy once at start, and §3b had stopped every container before §4; the lane restarts
the proxy later. Memo reported the same independently. Fixed on work/2027-e2cf (65b3d1efb): the
proxy is resolved on every tick inside the lane loop, and a lane that never had a proxy still
refuses `could-not-run`.

Criterion run: the fixed capture, started beside THIS lane after the cold reset, answered
`ok:smoke-lane-capture:samples=75:eproto=no:squid=4`. Its squid lines are CONNECTs to
models.opencode.ai:443 and opencode.ai:443, both TCP_TUNNEL/200. This lane did not hit EPROTO, so
2027-e2cf stays unmeasured.

## Claims of this release exercised

None was checked by name: there was no ledger row to read claims from.
