# Smoke e2e findings — v56.11.29.1, linux (yoga, Silverblue, immutable)

- verdict: **FAIL** (`fail:forge-lane-eproto`)
- tag: v56.11.29.1, rc commit 2553e85c35e85f9af322e4b96e102f09ed84b785, channel daily
- asset: tillandsias-linux-x86_64 sha256 6a6862306150293c3b58026e2ed5fcad8dbfa69d6e2a85f7f7919a182b168cf5
- run: 2026-11-30 03:23:51Z..03:47:25Z, evidence target/smoke-e2e on yoga (digests in refs/attest/smoke/linux/2553e85c3…)
- wipe: operator-approved for this run, including their own ollama container ("Wipe everything", 2026-11-29)
- requested by: macuahuitl-fedora (coordinator)

## Steps

| step | result |
|---|---|
| §1s signature | `cosign:verified:1/1` (cosign v3.1.6, checksum-pinned, in the builder toolbox) |
| §1 curl-install | install_exit=0; `tillandsias --version` = `Tillandsias v56.11.29.1` |
| §2 reset + credential clear | reset_exit=0; `ok:clear-vault-credentials: keychain:vault-shamir-share-v1 keychain:vault-root-token-v1 dir:vault-data (preserved: keychain:installation-uuid-v1)`; vault-data dir gone |
| §3 init from pristine | init_exit=0 |
| §3b shutdown | tillandsias-vault stopped cleanly. The one "did not stop cleanly" line is `ollama` (exit and oom empty): it's the operator's own `ollama-vulkan.service` user unit, which recreated the container after the reset. Not a tillandsias finding. |
| §4 forge lane | **FAIL**: opencode_exit=1, agent_turn=NO-TOKEN, no credential-guard stop |
| §4b egress | tillandsias-proxy alive alongside the lane |
| §4c health | vault unsealed; no stale evidence files |
| §0.2b ledger row | `NO LEDGER ROW for v56.11.29.1`. Expected: the coordinator adds rows at promotion, as for v56.11.28.x. |

## Finding 1: the cold lane's agent died on EPROTO again (2027-e2cf recurs)

The lane log, verbatim:

    note:opencode-local:lemonade-unavailable (http://127.0.0.1:13305/api/v1/models did not answer; no local agents added)
    [forge] push: no-credential — no GitHub sign-in is stored, ...
    > build · big-pickle
    Error: EPROTO: The TLS handshake failed. Does the server speak TLS on this port?
    Error: [OpenCode] forge session exited: stage 'opencode' attached command exited with status 1

This is the failure in 2027-e2cf, which is marked `implemented` but was never re-measured: its 2026-11-17 event says "the exit criteria were not re-run". Its closure needs 5 of 5 cold runs answering, or a named upstream-outage refusal instead of a bare EPROTO exit. This run is a bare EPROTO exit, so the criterion **fails**.

Rounds on yoga by version (`04-opencode.log`, archived evidence):

- v56.10.31.1: EPROTO
- v56.10.31.2: EPROTO
- v56.11.7.1: EPROTO
- v56.11.28.1: answered
- v56.11.28.2: answered
- v56.11.29.1: EPROTO

**Upstream at the time, measured after the lane died (2027-e2cf next_action):**

- host direct: `curl https://opencode.ai/zen/v1/models` gave http=200 with TLS verify ok, in 0.30 s;
- from the enclave through squid (`podman run --network tillandsias-enclave localhost/tillandsias-forge:latest curl -x http://10.0.42.4:3128 ...`): http=200 on 3 of 3 tries, 0.24–0.29 s.

So the upstream and the squid path both answered TLS minutes later. The failure is intermittent and on the agent's first request. It isn't a sustained outage.

Not done here: the 1941-tlsh debug capture (opencode `--log-level DEBUG`, `BUN_CONFIG_VERBOSE_FETCH=curl`). It needs extra cold lane turns against the shared opencode free-tier quota, and the operator declined extra repro turns on 2026-11-08.

## Claims of this release exercised

None was checked by name: there was no ledger row to read claims from. The lane failure stopped the run before the forge-side checks.
