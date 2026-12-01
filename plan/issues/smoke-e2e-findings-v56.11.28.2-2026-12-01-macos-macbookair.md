# Smoke e2e findings: v56.11.28.2, macOS (tlatoanis-macbook-air), 2026-12-01

The release is `v56.11.28.2` (pre-release), commit `61f9ca51a`. The macOS asset is
`tillandsias-tray-56.11.28.2-macos-arm64.tar.gz`, sha256 `db486be4…d356dbd129`
(from SHA256SUMS-macos). The operator approved this run, destructive steps
included, in the session.

**Verdict: FAIL, `fail:git-image-build-hung-guest-dns`.**
- Attestation: `refs/attest/smoke/darwin/61f9ca51aad5dd1b8c537c3c7bf7836685303500`.
- Record fragment: `plan/index.d/20261201t040610z-smoke-v56-11-28-2-darwin-b3a0622b.yaml`.

The run started at 2026-11-29T00:43:34Z. The evidence is on the host in
`target/smoke-e2e/` and only its digests are in the attestation.

## Step results

| Step | Result |
|---|---|
| Ledger row | `NO LEDGER ROW for v56.11.28.2`: README.md has no row for this tag (a finding, same as v56.11.28.1) |
| §1 install | `install_exit=0`; `--version` gave `tillandsias-tray 56.11.28.2 (git 61f9ca51a)`, an exact match; `cosign:verified:1/1` |
| §2 destroy | `ok:e2e-step2-macos:destroyed`, no residue; `credential-cold` (no share in the Keychain and none on disk) |
| §3 provision | `provision_exit=0` in 44 s; rootfs is fresh; diagnose shows provisioned, rootfs present, version matches |
| §4 forge lane | **FAIL**: the one-shot passed its 90 min budget and printed `failed:timeout`. The tray then never exited; it was killed by PID about 51 h later (`opencode_exit=143`, `agent_turn=NO-TOKEN`) |
| Credential step | UNMEASURED: the lane never reached the forge |

## What this release fixed, confirmed

- **2449-kxrb works on its first live run.** The lane printed `the guest powered
  off to boot its upgraded kernel before building anything (2449-kxrb); starting
  it again`. Boot 441dff92 ran `Linux 7.3.6-200.fc44` from the start. There was no
  oops, no btrfs shrinker fault and no vsock fault in about 51 h of guest uptime.
  The v56.11.28.1 crash (1810-sl5h) did not recur.
- **2450-gkop was not exercised.** The guest never died, so there was no stale
  connection for it to name.

## Finding 1: the git image build hangs forever on a network RUN step (new, filed 2518-ghng)

What the guest journal (boot 441dff92) shows:

1. vault, proxy and router all built by 00:47:37Z.
2. `status event: Setting up Git` at 00:47:37Z.
3. The git build's RUN step started at 00:47:43Z (`crun-buildah-buildah3517611702.scope`).
4. That scope **never deactivated**.
5. From 00:47:53Z to 00:50:06Z, systemd-resolved cycled `Using degraded feature set
   UDP/TCP … for DNS server 10.0.42.1`. After that the journal holds nothing but
   timers.
6. `/root/.cache/tillandsias/image-build-git.log` stops after three lines: decided=build,
   building, and the `host-ipv6-egress-dead` note. It was never written again.
7. After the guest restarted, `podman images` has no `tillandsias-git`.

So one RUN step of the git image blocked on network or DNS with no time limit. The
headless kept reporting "still running in its detached helper" for two days. The
build needs a per-step or overall deadline, and the failure should be named
(for example `fail:image-build-stalled:git:<step>`).

Evidence: `06-git-build-evidence.txt` and `06-git-build-journal-b2.txt` … `b4.txt`.
n=1. On v56.11.28.1 the same image path ran on the old kernel, so it gives no
comparison.

## Finding 2: the tray does not exit after the one-shot budget (new, filed 2519-txit)

The tray printed `one-shot passed its 90 min budget … removing
tillandsias-tillandsias-forge` and `failed:timeout`. Then it stayed alive for about 49 h
with the VM still running, until it was killed by PID. A one-shot that has given its
verdict must exit non-zero and stop the VM. `sample` of the hung process:
`04-tray-hang-sample.txt`.

## Finding 3: `--exec-guest` boots without the tray wipe the guest Vault (filed 2520-vwip, p0)

Each later `--exec-guest` boot logged that it was waiting up to 90 s for the host's
delivery and then `[tillandsias-vault] WIPING /var/lib/tillandsias/identity/vault-data`.
No tray was running, so nothing delivered the Keychain share.

**This is accidental, not designed.** The operator's rule (methodology/philosophy.yaml
`credentials_at_rest`) says a store is wiped only on positive evidence: a connected host
answered "no share", or a delivered share failed to unseal. A missing deliverer, such as no
tray or a CLI-mode guest boot, leaves the store sealed, never wiped. A wait that times out is
a missing deliverer.

**`warn:ca-key-prior-boot` and `warn:ca-reminted` are designed.** 2444-ckrb discards a guest
CA key stamped in a previous boot (its passphrase lived in tmpfs for that one boot) and
re-mints it: vault material is thrown away, not recovered. These lines are not a finding.

## Not looked at

The ledger row's claims (there is no row). The Linux and Windows claims of this
release are not applicable to this lane.
