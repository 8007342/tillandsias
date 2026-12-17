## ADDED Requirements

### Requirement: Installers verify a release signature, not only a checksum

Every installer (Linux `install.sh`, macOS, Windows) SHALL verify the downloaded binary's detached ML-DSA signature before moving it into place. A `SHA256SUMS` file fetched from the same origin SHALL NOT, on its own, count as verification. A missing or invalid signature SHALL stop the install with one plain-language line. This SHALL hold even on a host without OpenSSL 3.5+ or OpenSSH 10.6+.

#### Scenario: a release without a signature is refused
- **WHEN** the release has the binary and SHA256SUMS but no `.mldsa.sig`
- **THEN** the installer stops before replacing any installed binary
