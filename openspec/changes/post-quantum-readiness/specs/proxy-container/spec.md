## MODIFIED Requirements

### Requirement: Ephemeral CA chain (per-launch generation)

The system SHALL generate a fresh two-level CA chain (self-signed Root CA, Intermediate CA signed by it) on every proxy launch, with the key algorithm the cryptographic-agility inventory names for the enclave CA (not pinned here; target ML-DSA, order 2933-icq4). Key material SHALL live only on tmpfs (`$XDG_RUNTIME_DIR/tillandsias/proxy-certs/`) and never persist to disk. Since order 2609-gt7x the proxy does not consume the chain.

#### Files generated
| File | Purpose | Lifetime |
|------|---------|----------|
| `root.crt` | Root CA certificate, injected into forge containers for trust | Session (tmpfs) |
| `intermediate.crt` | Intermediate (enclave) CA cert, issuer of the local chain's leaves | Session (tmpfs) |
| `intermediate.key` | Intermediate CA private key, mode 0600, never delivered to the proxy | Session (tmpfs) |
| `ca-chain.crt` | Concatenated chain (intermediate + root), for client trust | Session (tmpfs) |

#### Scenario: Cert generation on proxy launch
- **WHEN** `ensure_proxy_running` is called
- **THEN** `generate_ephemeral_certs()` SHALL create root + intermediate CA certs on tmpfs
- **AND** the intermediate cert/key SHALL NOT be mounted into the proxy container
- **AND** the key algorithm SHALL match the inventory row for the enclave CA

#### Scenario: Cert rotation on restart
- **WHEN** the proxy container is restarted (e.g., version upgrade)
- **THEN** a completely new CA chain SHALL be generated
- **AND** the old chain SHALL be overwritten on tmpfs
- **AND** running forge containers SHALL continue working until restarted (they hold the old chain in memory)

#### Scenario: Session end destroys all key material
- **WHEN** the user logs out or reboots
- **THEN** all CA files on tmpfs SHALL be destroyed by the OS
- **AND** no CA keys SHALL remain on any persistent storage
