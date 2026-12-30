# Tasks — post-quantum-readiness

Packet orders are in brackets. Each task's closure is a refusal arm,
written to fail against today's code first.

## 1. Classical gaps and cheap PQ wins (p1)

- [ ] 1.1 The control-channel PSK comes from a real 256-bit secret, not the public binary's hash [2933-eyjw]
- [ ] 1.2 The installers verify a release signature before installing [2933-n2g4]
- [ ] 1.3 The git lane image moves to OpenSSH ≥10.6p2, with PQ KEX pinned on sshd and the client [2933-31vi]
- [ ] 1.4 reqwest/rustls 0.23 + aws-lc-rs negotiate X25519MLKEM768; the IPv6-first connect hang is fixed [2933-5ev3]

## 2. PQ authentication (p2)

- [ ] 2.1 OpenBao 2.7 trial in place of Vault 1.18, with PQ listener groups [2933-l4ll]
- [ ] 2.2 The enclave CA and its leaves move to ML-DSA [2933-icq4]
- [ ] 2.3 SSH certs and SSHSIG approvals move to ssh-mldsa44-ed25519 on a file-based CA [2933-pzdg]
- [ ] 2.4 The macOS approval key moves to SecureEnclave ML-DSA [2933-lnx4]
- [ ] 2.5 Releases are dual-signed (cosign + ML-DSA), with the verifier in our binary [2933-565z]

## 3. Conformance and hygiene (p3)

- [ ] 3.1 Hashes and HKDF move to SHA-384/512 where CNSA applies [2933-pk90]
- [ ] 3.2 The legacy GPG repo-key mode is deleted [2933-mnus]
- [ ] 3.3 The upstream blockers are tracked, with re-check dates [2933-2z5x]
