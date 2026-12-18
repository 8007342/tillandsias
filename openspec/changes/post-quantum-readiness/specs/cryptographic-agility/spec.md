## ADDED Requirements

### Requirement: A checked cryptographic inventory

The project SHALL keep one machine-readable inventory of every cryptographic mechanism it uses or depends on. Each row SHALL give the mechanism, its algorithm and parameters, who controls it (our code, a dependency default, an external service, or the OS), what it protects, and its PQ status (`classical`, `hybrid`, `pq`, or `blocked-upstream` with a re-check date). A gate SHALL fail when code adds a key-generation, signing, TLS or SSH configuration site that no inventory row names.

#### Scenario: an unlisted key-generation site is refused

- **WHEN** a change adds an `ssh-keygen -t`, `openssl genpkey` or TLS client-builder site that no inventory row names
- **THEN** the inventory guard fails and names the site

### Requirement: No new classical-only key establishment

A new channel that carries secrets SHALL NOT use classical-only key establishment. It SHALL use a hybrid PQ key exchange, or a symmetric key that is genuinely secret and at least 256 bits.

#### Scenario: a new TLS client without a PQ group is refused

- **WHEN** a new Rust TLS client is configured whose key-exchange groups include no ML-KEM hybrid
- **THEN** the inventory guard fails and names the client

### Requirement: Hybrid PQ key exchange on every channel we control

Every TLS endpoint and client we configure SHALL offer X25519MLKEM768 first, or SecP384r1MLKEM1024 where CNSA 2.0 applies. Every SSH server and client we configure SHALL pin a PQ hybrid KEX (`mlkem768x25519-sha256` or `sntrup761x25519-sha512`). Fallback to a classical group SHALL be allowed only toward peers we do not control, and SHALL be recorded in the inventory.

#### Scenario: an enclave TLS handshake is hybrid

- **WHEN** a Tillandsias client connects to an enclave TLS listener
- **THEN** the negotiated key-exchange group is an ML-KEM hybrid

#### Scenario: the git lane sshd refuses classical KEX

- **WHEN** an SSH client offers only curve25519-sha256 to the git lane sshd
- **THEN** the key exchange fails

### Requirement: Release artifacts carry a PQ signature our binary verifies

Every release artifact SHALL carry a detached ML-DSA signature in addition to its cosign bundle. The installed binary, and every installer, SHALL verify the ML-DSA signature against a public key compiled into the verifier, and SHALL refuse an artifact whose signature is missing or invalid. Verification SHALL NOT depend on the host's OpenSSL or OpenSSH version.

#### Scenario: a tampered artifact is refused

- **WHEN** an artifact is modified after signing
- **THEN** the verifier refuses it with a signature-mismatch verdict, and nothing is installed

### Requirement: PQ readiness is reviewed on dated checkpoints

Every inventory row in state `blocked-upstream` SHALL carry a re-check date. A check SHALL report rows whose date has passed as overdue.

#### Scenario: an overdue blocker is reported

- **WHEN** the current date is past a `blocked-upstream` row's re-check date
- **THEN** the check reports the row as overdue and names it
