# Post-quantum readiness audit — 2026-12-17

Umbrella order 2933-pqcr. Spec change: `openspec/changes/post-quantum-readiness/`.
Trigger: the NSA press release on an immediate transition to PQC (Dec 2026), advisory
PP-26-4956, CNSA 2.0 FAQ v2.2, and NIST IR 8547 final. Sources are in the change's proposal.

## Operator rulings (verbatim)

> "Yes, try OpenBao, and yes, let's accept that C dependency. Se how bad it is, and how
> large it is, should we re-write it in pure rust 🙂 ? Approved C dependency meanwhile."

## Inventory (code audit at 28e2f41bb)

| # | Mechanism | Today | Packet |
|---|---|---|---|
| 1 | Outbound Rust TLS | reqwest 0.11 → rustls 0.21.12 + ring 0.17: X25519 only | 2933-5ev3 |
| 2 | Control channel (tillandsias-secure-channel) | Noise_NNpsk0_25519_ChaChaPoly_BLAKE2s; PSK = HKDF-SHA256(SHA-256 of the public release binary); carries the Vault root token and the unseal share | 2933-eyjw |
| 3 | Enclave CA and Vault TLS leaf | RSA-2048 via the openssl CLI (headless main, vault_bootstrap) | 2933-icq4 |
| 4 | Preview/proxy CA | spec says EC P-256; code uses RSA-2048 (drift, fixed by the delta) | 2933-icq4 |
| 5 | Vault | HashiCorp 1.18, Shamir 1-of-1, HKDF-SHA256 first-boot key; no PQ anywhere | 2933-l4ll |
| 6 | Git lane sshd | alpine:3.20 OpenSSH, KEX not pinned | 2933-31vi |
| 7 | SSH CAs, SSHSIG approvals, licence acks | ed25519 / sk-FIDO2 / Secure Enclave P-256 | 2933-pzdg, 2933-lnx4 |
| 8 | Release signing | cosign keyless (Fulcio ECDSA P-256), SHA-256 sums | 2933-565z |
| 9 | Installers | same-origin SHA256SUMS, no signature verified | 2933-n2g4 |
| 10 | Hashes / HKDF | SHA-256 throughout | 2933-pk90 |
| 11 | Legacy GPG repo key | RSA-4096 in generate-repo-key.sh | 2933-mnus |
| 12 | Authenticode, Apple codesign, Nix ed25519, GitHub TLS, Hello/TPM/FIDO2 | vendor-controlled, classical | 2933-2z5x |

Also seen: `danger_accept_invalid_certs` on a localhost probe (fold into 2933-icq4 once the
enclave chain is trusted).

## Top risks

1. The control-channel PSK is derivable by anyone holding the public binary, so the channel is
   effectively unauthenticated X25519. That is a classical bug today, and a harvest target for later.
2. Installers trust whatever the download origin serves.
3. Long-lived secrets (refresh tokens, the unseal share) cross classical-only TLS and Noise: harvest-now-decrypt-later.
4. Release and licence signatures are classical but must stay valid for years.
5. Spec drift: the proxy spec pinned P-256 while the code generates RSA-2048.

## Measurements (aws-lc-rs vs alternatives, rustls 0.23.49, stripped linux-musl)

| Provider | Binary | Clean build | PQ group |
|---|---|---|---|
| ring | 2.09 MB | 7.2 s | X25519 only |
| aws-lc-rs 1.20 | 4.22 MB | 14.5 s | X25519MLKEM768 |
| rustls-rustcrypto | 2.39 MB | — | none, not for production |
| graviola 0.4.6 | 3.53 MB | — | X25519MLKEM768; needs AVX2/ADX/BMI2 |

aws-lc-rs needs only a C compiler; windows-gnu built in the toolbox. A pure-Rust rewrite is not
recommended yet: graviola is the fallback, re-evaluated at the review dates. The IPv6-first connect
hang seen in the harness is tracked in 2933-5ev3.
