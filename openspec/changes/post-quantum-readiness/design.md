# Design — post-quantum-readiness

## Policy

1. **Hybrid first.** Each channel we control moves to a hybrid of a
   classical and a PQ algorithm, never to pure PQ alone. A theoretical
   quantum attack on the lattice maths behind ML-KEM and ML-DSA was published
   in 2026-12, and NIST remains confident in them, so a hybrid keeps the
   classical guarantee.
   - TLS uses X25519MLKEM768 (RFC 10024, Recommended=Y).
   - SSH uses mlkem768x25519-sha256, the OpenSSH default since 10.0.
   - SSH signatures use ssh-mldsa44-ed25519 (OpenSSH 10.6p2+).
2. **The end state is CNSA 2.0, where a channel can reach it.** That means
   ML-KEM-1024 (as SecP384r1MLKEM1024 when hybrid), ML-DSA-87, SHA-384/512
   and AES-256. X25519MLKEM768 is not CNSA-compliant. It is the step
   available now, and each row names its CNSA follow-up.
3. **Agility over pinning.** Specs name the policy and the inventory, not an
   algorithm. The inventory is the one place that records what each
   mechanism uses today.

## Inventory (condensed; full table in the plan issue)

| Mechanism | Today | Controlled by | Path |
|---|---|---|---|
| Outbound Rust TLS | rustls 0.21 + ring, X25519 only | dependency | rustls 0.23 + aws-lc-rs: X25519MLKEM768 |
| Host-guest-container control channel | Noise NNpsk0 25519/ChaChaPoly; PSK derived from the public release binary's hash | our code | a real 256-bit secret PSK (symmetric PQ), then a hybrid KEM |
| Enclave CA and Vault TLS leaf | RSA-2048, SHA-256 | our code (openssl CLI) | ML-DSA (OpenSSL 3.5+, rustls 0.23 aws-lc-rs verify) |
| Vault | HashiCorp 1.18: no PQ in PKI, transit or the listener | Vault | OpenBao 2.7: PQ listener groups, ML-DSA PKI and transit |
| Git lane sshd | alpine:3.20 OpenSSH, KEX unpinned | our image | OpenSSH ≥10.6p2, PQ KEX pinned |
| SSH user certs, SSHSIG approvals, licence acks | ed25519 / FIDO2 sk / Secure Enclave P-256 | our code + OpenSSH + OS | ssh-mldsa44-ed25519 on a file-based CA; macOS SecureEnclave ML-DSA |
| Release signing | cosign keyless (ECDSA P-256), SHA-256 sums | Sigstore | dual-sign: cosign + a detached ML-DSA signature |
| Installers | SHA256SUMS from the same origin, no signature check | our code | verify the ML-DSA signature (and cosign where present) |
| Windows/macOS code signing, container signing, GitHub API TLS, Hello/TPM/FIDO2 | classical | vendors | blocked upstream; tracked |

## Decisions

- **aws-lc-rs is approved** (operator, 2026-12-17). Measured on rustls 0.23.49
  against ring, on stripped release binaries: +2.1 MB per binary and +7 s per
  clean build (+11 s for windows-gnu). It needs no new tools beyond the C
  compiler ring already needs. Static musl and windows-gnu built.
  X25519MLKEM768 was negotiated live against Cloudflare and Google.
- **A pure-Rust rewrite is not recommended now.**
  - `rustls-rustcrypto` has no ML-KEM group and is marked "do not use in
    production".
  - RustCrypto `ml-kem` and `ml-dsa` are unaudited.
  - **graviola** (pure Rust, negotiates X25519MLKEM768, 3.5 MB) is the
    documented fallback. It needs AVX2/ADX/BMI2-class x86_64 or aarch64,
    which conflicts with low-end hosts.
  - Re-evaluate at the review dates.
- **OpenBao 2.7 trial** in place of Vault 1.18 (operator: "try OpenBao").
  Vault is disposable by policy, so the migration is a rebuild, not a data
  move.
- **Releases are dual-signed.** Cosign stays, and a detached ML-DSA
  signature is added and verified by code inside our binary. End-user
  machines cannot be assumed to have OpenSSL 3.5+ or OpenSSH 10.6+.
- **Approval keys are per OS.**
  - macOS: a SecureEnclave ML-DSA key (CryptoKit, OS 26).
  - Linux: an ssh-mldsa44-ed25519 software key.
  - FIDO2 sk keys and Windows Hello stay classical until upstream ships PQ.

## Blocked upstream (re-check dates)

| Blocker | Re-check |
|---|---|
| cosign native ML-DSA (cosign#5269, v4.0.0 planning) | 2027-03-01 |
| Container image signing (sigstore/GPG) | 2027-03-01 |
| GitHub verification of PQ commit signatures; api.github.com PQ TLS | 2027-03-01 |
| Windows Hello / TPM 2.0 v1.85 / FIDO2 ML-DSA keys | 2027-06-01 |
| Merkle Tree Certificates in the WebPKI | 2027-06-01 |
| rustls SecP384r1MLKEM1024 in a stable release (the CNSA hybrid) | 2027-03-01 |
