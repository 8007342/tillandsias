# Proposal — post-quantum-readiness

Umbrella order: `2933-pqcr`. Audit date 2026-12-17.

## Why

- NSA press release (about 2026-12-02), "NSA advises immediate transition to
  post-quantum cryptography to protect nation":
  https://www.nsa.gov/Press-Room/Press-Releases-Statements/Press-Release-View/Article/4662430/nsa-advises-immediate-transition-to-post-quantum-cryptography-to-protect-nation/
  It asks owners and vendors of National Security Systems to "immediately
  accelerate the transition" to PQC, prompted by recent disclosures that
  affect cryptosystems in use, plus harvest-now-decrypt-later collection.
- Cybersecurity advisory PP-26-4956 (2026-12-01), six immediate actions:
  inventory, TLS 1.3 with PQC (hybrids per RFC 10024), PQC CAs, re-issue and
  re-sign, remove non-PQC defaults, isolate what cannot move:
  https://media.defense.gov/2026/Dec/01/2004039413/-1/-1/0/CSA_Immediate_Actions_Push_Toward_PQC.PDF
- CNSA 2.0 FAQ v2.2 (2026-10): ML-KEM-1024, ML-DSA-87, LMS/XMSS for
  software and firmware signing, AES-256, SHA-384/512. Required in new NSS
  acquisitions from 2027-01-01; mandated for use by 2031-12-31:
  https://media.defense.gov/2022/Sep/07/2003071836/-1/-1/0/CSI_CNSA_2.0__FAQ_v2.2.PDF
- NIST IR 8547 (final, 2026-10-27): RSA, ECDSA, EdDSA and ECDH are deprecated
  after 2030 and disallowed after 2035: https://csrc.nist.gov/pubs/ir/8547/final

Tillandsias is not an NSS. It still holds long-lived secrets (provider
refresh tokens, the Vault unseal share) and ships long-lived signatures
(releases, licence acknowledgements), so harvest-now-decrypt-later and
forge-later both apply. Today no spec, methodology file or line of code
mentions PQC.

## What changes

- A new capability, `cryptographic-agility`: a checked inventory, hybrid PQ
  key exchange on every TLS and SSH channel we control, no new classical-only
  key establishment, PQ release signatures verified by our own binary, and
  dated review points.
- `proxy-container`: the CA-chain requirement stops pinning EC P-256. The
  code has already drifted to RSA-2048, and the algorithm now follows the
  agility policy.
- `binary-signing`: an ML-DSA signature alongside cosign.
- `install-progress`: installers verify a signature, not only a same-origin
  SHA256SUMS.
- `tillandsias-vault`: an OpenBao trial with PQ listener groups.

## Operator rulings (2026-12-17, verbatim)

"Yes, try OpenBao, and yes, let's accept that C dependency. Se how bad it
is, and how large it is, should we re-write it in pure rust 🙂 ? Approved C
dependency meanwhile."

## Impact

Rust TLS (reqwest/rustls/aws-lc-rs), the enclave CA, the Vault image, the git
lane image (OpenSSH), the approval signers (Linux, macOS, Windows), the
release workflow, and the installers. The plan is in
`plan/issues/post-quantum-readiness-2026-12-17.md`.
