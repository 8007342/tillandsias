# Smoke e2e findings — v56.11.28.2 — 2026-11-29 — windows — doris

- run_start: 2026-11-29T07:50:33Z
- evidence_dir: target/smoke-e2e (on doris; digests in refs/attest/smoke/msys/61f9ca51…)
- signature_verification: not re-run here; the operator installed from the unstable channel installer
- credential_step: unmeasured (the run failed at the vault Ready gate before any forge lane)

## Run 2026-11-29T07:50Z→08:20Z — **FAIL** (tag v56.11.28.2, platform msys, regime msys-wsl2)

FAIL v56.11.28.2 windows: the tray installed and reached the guest, but the guest's Vault never became Ready. The CA key from a previous distro run could not be decrypted, and #1733 (2444-ckrb) kept it instead of discarding it.

| step | result |
|---|---|
| install | the operator installed 56.11.28.2 (the tray tooltip reads `Tillandsias 56.11.28.2`; the guest reports `tillandsias-headless --version`: v56.11.28.2) |
| VM | `VM handshake success`, wire_version=4, wsl-boot 11.3 s |
| Vault Ready gate | `warn:ca-key-pass-mismatch … the key is kept, not re-minted (2096-e3te)` every 30 s, then `blocked:ready-gate:vault: Ready withheld; the Vault bring-up still fails after 900s: ca-key-unavailable`. The tray showed "VM failed". |
| CA state | the kernel btime is 2026-11-28T18:24:41Z. `intermediate.key` has mtime 18:24:47Z and no `intermediate.key.boot` stamp (it was minted by an earlier build). |
| workaround | the operator ran `wsl --unregister tillandsias` and relaunched the tray. It provisioned fresh, reached Ready, signed in to GitHub and Cloudflare, and listed remote repos. **That Ready followed a destructive workaround and does not count as a pass.** |

## Findings

1. **New: 2468-ckin.** #1733 decides that a key predates "this boot" from the KERNEL's boot (`boot_id`, `btime`), but the guest passphrase lives on the distro's `/run` tmpfs. On WSL, a distro restart (the installer, `wsl --terminate`, an idle stop) wipes `/run` while the utility VM's kernel keeps running. The dead key then looks like a same-boot mismatch, and 2096-e3te keeps it forever. Fix, approved by the coordinator: an instance token in `/run`, minted together with the passphrase, stamped beside the key; for unstamped keys, a key older than the passphrase file is stale. Red first, on a distro restart with an unchanged kernel boot.
2. **Not yet measured:** the reboot criteria agreed with the coordinator, in which a full restart re-mints exactly once and a same-boot tray restart keeps the key. They stay open until a release carries 2468-ckin.
