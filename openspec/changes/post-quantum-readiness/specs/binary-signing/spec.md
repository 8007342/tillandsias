## ADDED Requirements

### Requirement: Releases are dual-signed with a PQ signature

Every signable release artifact SHALL carry, besides its `.cosign.bundle`, a detached ML-DSA signature (`<artifact>.mldsa.sig`). The private key SHALL live only in the release workflow's secret store, and the public key SHALL be compiled into the Tillandsias verifier. Cosign keyless signing SHALL stay until cosign ships a PQ algorithm (tracked by order 2933-2z5x).

#### Scenario: both signatures are published
- **WHEN** a release is published
- **THEN** every signable artifact has both `<artifact>.cosign.bundle` and `<artifact>.mldsa.sig`

#### Scenario: a tampered artifact fails the PQ check
- **WHEN** a byte is appended to a signed artifact
- **THEN** the Tillandsias verifier refuses it with a signature-mismatch verdict
