## REMOVED Requirements

### Requirement: HTTPS cache interception uses generated CA material
<!-- req-id: 49ce05dd -->
**Reason**: Squid no longer bumps any connection and has no cache, so no proxy
path prepares CA material "before Squid starts SSL bumping traffic". Measured on
memo 2026-12-05: 1346 `TCP_TUNNEL`, 9 `TCP_MISS`, 0 hits in about 62 minutes.
Operator ruling 2026-12-05, order 2609-gt7x.
**Migration**: The proxy entrypoint generates a throwaway self-signed listener
pair (`proxy-container`, "The proxy holds no enclave CA material"). The
serialized, atomic generation of the enclave CA itself is unchanged and stays
owned by `reverse-proxy-internal` ("Concurrent launch does not publish partial
CA files").

### Requirement: HTTPS interception is exact-host, step-aware, and fail-closed
<!-- req-id: 254c9eee -->
**Reason**: There is no interception left to scope. The exact-host bump of
`release-assets.githubusercontent.com` produced no cache hit in real use (signed
URLs rotate about every 120 s and the query is part of the key; StoreID
normalisation was rejected, 594-b4qq) and it broke lemond's downloader in the
inference container with curl error 60 (2555-xx2m).
**Migration**: `proxy-container`, "TLS is peeked, then spliced or terminated,
never bumped" replaces it. Every TLS connection keeps end-to-end trust.

## RENAMED Requirements

- FROM: `### Requirement: Runtime containers trust the Tillandsias proxy CA`
- TO: `### Requirement: Runtime containers trust the Tillandsias enclave CA`

## MODIFIED Requirements

### Requirement: The intermediate CA private key is never world-readable
<!-- req-id: b036cfc1 -->

The enclave CA's PRIVATE key MUST NOT be readable by other local users at any
point in its lifetime, and MUST NOT be delivered to the proxy container at all.
Any local uid that can read this key can mint certificates every enclave client
trusts, so a widened mode is a trust-boundary break, not an inconvenience.

Until order 2609-gt7x Squid held this key so it could mint leaves for the one
host it bumped. It bumps nothing now and holds no enclave CA material; the key's
remaining consumers are the host-side issuers of the local chain (the Vault TLS
leaf and the rest of the chain this spec keeps).

This requirement was learned twice and is written down so it is not learned
a third time: `755-qcxh` found the key world-readable in `/tmp`, and
`772-shi9` found two macOS guest preambles re-widening it to `0644` on every
login and cloud-project read, justified by a comment claiming Squid needed
it — a claim that had already been false since the secret channel landed, and
is now false twice over.

#### Scenario: The proxy starts without the key

- **WHEN** the enclave proxy container starts
- **THEN** its run arguments MUST carry no mount, secret or environment value
  that delivers the enclave CA private key
- **AND** the entrypoint MUST start without it, never refusing to start
  because the key is absent

#### Scenario: No code path widens the key

- **WHEN** any host or guest code path creates, reads or repairs the enclave CA
  key
- **THEN** it MUST NOT `chmod` the key wider than `0600`
- **AND** a pre-existing widened key MUST be healed DOWN on the next ensure
  or diagnose pass, including on paths that skip generation because the key
  already exists

### Requirement: Runtime containers trust the Tillandsias enclave CA
<!-- req-id: 7bc09274 -->

Containers that reach enclave-local HTTPS services (Vault, and any other
service whose leaf the enclave CA signs) MUST install the mounted Tillandsias
CA into the container trust store before network clients run. The forge image
SHALL preserve the immutable vendor roots and expose a forge-owned ephemeral
bundle through the distribution's system-default trust path. One shared
rootless initializer SHALL atomically compose the vendor roots and runtime CA
before any entrypoint network work; launchers and entrypoints SHALL NOT select
CA files with `GIT_SSL_CAINFO`, `SSL_CERT_FILE`, `REQUESTS_CA_BUNDLE`, or
`NODE_EXTRA_CA_CERTS`.

The trust composition is unchanged by order 2609-gt7x. What changed is its
reason: the proxy no longer presents any certificate the CA signed, so this
trust exists for the local chain only, and public origins are verified against
the vendor roots through a spliced connection.

#### Scenario: Rootless forge initializes one system-default bundle

- **WHEN** a forge or maintenance container starts with `/run/tillandsias/ca-chain.crt` mounted read-only
- **THEN** the shared entrypoint library SHALL atomically compose it with the image-baked vendor roots under `/run/tillandsias`
- **AND** Git, curl, Node, and Python SHALL validate through the distribution's standard trust lookup
- **AND** the unprivileged forge user SHALL have no write access to the immutable vendor bundle or any host trust store

#### Scenario: CA mount is missing

- **WHEN** a container starts without the expected enclave CA mount
- **THEN** startup MUST make that condition diagnosable
- **AND** package-manager TLS failures MUST not be hidden by silently disabling trust checks

#### Scenario: A public origin is verified against vendor roots, not the enclave CA

- **WHEN** a client in a runtime container downloads from a public HTTPS origin
  through the proxy
- **THEN** the certificate it verifies MUST be the origin's own
- **AND** no certificate signed by the enclave CA SHALL be presented for a
  public hostname

## ADDED Requirements

### Requirement: The local certificate chain is kept when the proxy stops intercepting
<!-- req-id: 51b6ce6d -->

Operator ruling, 2026-12-05 (order 2609-gt7x), verbatim: "We do want our local
certificate chain for the local web servers to use HTTPS, and every local
connection to our sockets should be secured, so only remove the squid and its
cache certificates, and leave the rest of the certificate chain untouched."

Removing Squid's cache and Squid's use of the CA MUST NOT remove, weaken or
bypass any other part of the local certificate chain. The following MUST stay
in force exactly as their owning specs state them:

- the enclave CA, its generation and its rotation;
- Vault's HTTPS listener with a leaf signed by the enclave CA, and clients
  verifying it through `VAULT_CACERT` (`tillandsias-vault`);
- the git mirror's `ca-trust` directory and its rotation watcher;
- the preview CA and the leaves it signs for the local HTTPS web servers
  (`local-web-preview`);
- the forge system-trust composition (this spec, "Runtime containers trust the
  Tillandsias enclave CA");
- the inference image's CA injection.

A local connection that is secured by TLS today MUST stay secured by TLS with
verification on. No change made under this order MAY replace a verified local
HTTPS connection with plaintext, or disable verification with `curl -k`,
`VAULT_SKIP_VERIFY`, `NODE_TLS_REJECT_UNAUTHORIZED=0`, `GIT_SSL_NO_VERIFY`,
`DONT_VERIFY_PEER` or an equivalent.

#### Scenario: Vault is still reached over verified HTTPS

- **WHEN** an enclave client or the host reaches Vault after the proxy cache is
  retired
- **THEN** the address is `https://` and the client verifies the leaf against
  the enclave CA
- **AND** the connection fails closed when no readable CA is available

#### Scenario: A local web server still gets an HTTPS leaf from the preview CA

- **WHEN** a local web preview is opened after the proxy cache is retired
- **THEN** its leaf is signed by the preview CA exactly as `local-web-preview`
  requires
- **AND** the enclave CA is still never host-trusted

#### Scenario: The only CA consumer that went away is Squid

- **WHEN** the consumers of enclave CA material are listed before and after
  order 2609-gt7x
- **THEN** the proxy container is the only consumer removed
- **AND** no trust anchor, TLS listener or verification step outside the proxy
  container is removed
