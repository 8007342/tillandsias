## REMOVED Requirements

### Requirement: Caching HTTP/HTTPS proxy with ssl-bump MITM architecture
<!-- req-id: ea5f7215 -->
**Reason**: The proxy no longer caches and no longer intercepts TLS (operator
ruling 2026-12-05, order 2609-gt7x). Measured on memo that day: 1346
`TCP_TUNNEL`, 9 `TCP_MISS`, 0 hits in about 62 minutes. The "persistent volume"
this requirement claimed never existed: nothing was mounted at
`/var/spool/squid`.
**Migration**: Replaced by "The proxy forwards and stores nothing" (4d94694b)
and "TLS is peeked, then spliced or terminated, never bumped" (0513fef4).

### Requirement: SSL bump policy is step-aware and narrowly selective
<!-- req-id: 264e3f3a -->
**Reason**: The selective bump of `release-assets.githubusercontent.com` is
removed, so there is no bump ACL to keep narrow. The step-1 peek and the
`ssl_bump splice all` fallback survive in the replacement.
**Migration**: "TLS is peeked, then spliced or terminated, never bumped"
(0513fef4).

### Requirement: Release-asset caching preserves origin semantics
<!-- req-id: cf4a2b9c -->
**Reason**: There is no cache and no `refresh_pattern`. The requirement's own
second scenario already forbade claiming a HIT without a repeated `TCP_HIT`
trace, and the 2026-12-05 audit found none: signed query strings rotate about
every 120 s and stay part of the key. StoreID normalisation was rejected by the
operator (594-b4qq closed, 2597-x7gq obsolete).
**Migration**: None. `strip_query_terms on` stays as log privacy for plain-HTTP
requests ("Proxy request telemetry").

### Requirement: Upstream TLS verification
<!-- req-id: 7fdd474c -->
**Reason**: The proxy originates no TLS of its own. `tls_outgoing_options` is
removed with the bump, and a spliced connection is verified by the client
against the origin's real certificate.
**Migration**: The prohibition on `DONT_VERIFY_PEER` and `DONT_VERIFY_DOMAIN`
moves into "TLS is peeked, then spliced or terminated, never bumped"
(0513fef4).

## ADDED Requirements

### Requirement: The proxy forwards and stores nothing
<!-- req-id: 4d94694b -->
The system SHALL build and run a `tillandsias-proxy` container that provides an
allowlisting HTTP/HTTPS forward proxy for the enclave. The proxy SHALL be Squid.
It MUST NOT keep a cache store of any kind: the configuration MUST contain
`cache deny all`, and MUST NOT contain `cache_dir`, `refresh_pattern`, a
StoreID or URL-rewriting program, or a cache initialisation step (`squid -z`)
in the entrypoint. No volume SHALL be mounted for proxy cache data.

`cache_peer` is not a cache. It is Squid's directive for an upstream proxy, and
it stays, because it is how `*.localhost` requests reach the router.

@trace spec:proxy-container, order:2609-gt7x

#### Scenario: HTTP request to an allowlisted domain
- **WHEN** a container sends an HTTP request to `registry.npmjs.org` through port 3128
- **THEN** the proxy SHALL forward the request to the origin
- **AND** it SHALL NOT store the response

#### Scenario: The same resource requested twice
- **WHEN** two containers request the same URL one after the other
- **THEN** the proxy SHALL contact the origin both times
- **AND** the access log SHALL contain no `TCP_HIT`, `TCP_MEM_HIT` or `TCP_REFRESH_*` result

#### Scenario: The config carries no cache store
- **WHEN** `images/proxy/squid.conf` and the generated tier-port include are read
- **THEN** `cache deny all` is present
- **AND** no `cache_dir`, `refresh_pattern`, `store_id_program` or `sslcrtd_program` line is present

#### Scenario: Request to non-allowlisted domain blocked (port 3128)
- **WHEN** a container sends a request to `evil.example.com` through port 3128
- **THEN** the proxy SHALL deny the request
- **AND** log the denied domain prominently via `--log-proxy`

### Requirement: TLS is peeked, then spliced or terminated, never bumped
<!-- req-id: 0513fef4 -->
The ssl-bump policy SHALL use an `at_step SslBump1` ACL so `peek` runs only
once and exposes the ClientHello SNI. At `SslBump2` the only terminal actions
SHALL be `terminate`, used by a tier port for an SNI outside its tier, and
`splice`. The last rule SHALL be `ssl_bump splice all`. The configuration MUST
NOT contain an `ssl_bump bump` or `ssl_bump stare` rule for any host, and the
listeners MUST set `generate-host-certificates=off`.

The proxy originates no TLS of its own, so it has no `tls_outgoing_options`.
Origin certificate and hostname verification is the client's, end to end.
`DONT_VERIFY_PEER` and `DONT_VERIFY_DOMAIN` MUST NOT appear in the
configuration.

@trace spec:proxy-container, spec:security-privacy-isolation, order:2609-gt7x

This order is semantic, not cosmetic: Squid 6 evaluates every rule at every
SSL-bump step and applies the first possible match. `ssl_bump peek all` would
match at `SslBump2` as well.

#### Scenario: HTTPS request to an allowlisted domain
- **WHEN** a container sends an HTTPS request to `crates.io` through port 3128
- **THEN** the proxy SHALL peek at the TLS ClientHello to read the SNI
- **AND** splice (tunnel) the connection to the origin without decryption
- **AND** log it as `TCP_TUNNEL`

#### Scenario: The former bump target is spliced like every other host
- **WHEN** a container follows a GitHub release redirect to
  `release-assets.githubusercontent.com`
- **THEN** the proxy SHALL splice the connection
- **AND** the client SHALL see GitHub's own certificate and verify it against
  its vendor roots, with no enclave CA in the path

#### Scenario: A tier port terminates an SNI outside its tier
- **WHEN** a client connects through a tier port and the SNI is not in that tier
- **THEN** the proxy SHALL terminate the connection at `SslBump2`
- **AND** no bytes SHALL reach the origin

#### Scenario: A bump rule is refused
- **WHEN** a change adds `ssl_bump bump` or `ssl_bump stare` to the proxy configuration
- **THEN** the proxy shape litmus SHALL fail

### Requirement: The proxy holds no enclave CA material
<!-- req-id: bcc07437 -->
The proxy container MUST NOT receive the enclave CA certificate or its private
key: no bind mount, no runtime secret file and no podman secret SHALL deliver
`intermediate.crt`, `intermediate.key` or `tillandsias-ca-key` to it. The proxy
MUST NOT run a certificate generator helper or keep a certificate database.

Squid will not parse an `ssl-bump` listener without a certificate, and those
listeners are what make the SNI peek and the tier `terminate` possible. The
proxy entrypoint SHALL therefore generate a throwaway self-signed key pair
inside the container at every start, before the first squid invocation, in the
container's runtime directory with the key mode `0600`. That pair is signed by
nothing, trusted by nothing, never leaves the container, and is never presented
on a spliced connection.

@trace spec:proxy-container, order:2609-gt7x

#### Scenario: Proxy starts with no CA mounted
- **WHEN** the proxy container is launched with no CA certificate, no CA key and no CA secret
- **THEN** the entrypoint generates the listener pair and squid parses its configuration
- **AND** the proxy listens on its ports

#### Scenario: Loss of the CA key does not stop the proxy
- **WHEN** the enclave CA key or its runtime secret file is absent or unreadable on the host
- **THEN** a proxy start or restart SHALL still succeed
- **AND** the failure SHALL surface only in the components that issue from the CA

#### Scenario: The listener pair is not the enclave CA
- **WHEN** the certificate at the listener path is inspected
- **THEN** it is self-signed, with an issuer that is not the enclave CA
- **AND** it differs after every container start

## MODIFIED Requirements

### Requirement: Ephemeral CA chain (per-launch generation)
<!-- req-id: 14883356 -->
The system SHALL generate a fresh two-level CA chain on every proxy launch. The chain SHALL consist of a self-signed Root CA and an Intermediate CA signed by the root, both using EC P-256 keys. All key material SHALL be stored on tmpfs (`$XDG_RUNTIME_DIR/tillandsias/proxy-certs/`) and SHALL be destroyed when the session ends (logout/reboot). No CA keys SHALL persist to disk.

The chain is the enclave's local certificate chain. Since order 2609-gt7x the proxy is not one of its consumers: generation and rotation are unchanged, and only the delivery to Squid is removed.

@trace spec:proxy-container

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
- **AND** the operation SHALL complete in under 10ms (EC P-256 key generation)

#### Scenario: Cert rotation on restart
- **WHEN** the proxy container is restarted (e.g., version upgrade)
- **THEN** a completely new CA chain SHALL be generated
- **AND** the old chain SHALL be overwritten on tmpfs
- **AND** running forge containers SHALL continue working until restarted (they hold the old chain in memory)

#### Scenario: Session end destroys all key material
- **WHEN** the user logs out or reboots
- **THEN** all CA files on tmpfs SHALL be destroyed by the OS
- **AND** no CA keys SHALL remain on any persistent storage

### Requirement: Dual-port architecture
<!-- req-id: 25da0ed6 -->
The proxy SHALL listen on two ports with different access policies. Both ports SHALL be `ssl-bump` listeners using the same throwaway listener pair, for the SNI peek only. The port determines which ACL rules apply.

@trace spec:proxy-container

| Port | Name | Domain policy | TLS handling | Use case |
|------|------|---------------|--------------|----------|
| 3128 | Strict | Allowlisted domains only | Peek, then splice | Runtime forge containers |
| 3129 | Permissive | All domains allowed | Peek, then splice | Reserved for future use |

#### Scenario: Port 3128 strict filtering
- **WHEN** a forge container sends a request through port 3128
- **THEN** only domains matching `allowlist.txt` SHALL be permitted
- **AND** all other domains SHALL be denied, answered with a TCP reset (`deny_info TCP_RESET`) rather than an HTTP error page

#### Scenario: Port 3129 permissive access
- **WHEN** a request is sent through port 3129
- **THEN** all domains on SSL ports (443, 8443) SHALL be permitted
- **AND** domain filtering SHALL NOT apply

### Requirement: Image builds bypass the proxy
<!-- req-id: e830edd8 -->
Container image builds (via `build-image.sh`) SHALL NOT route through the proxy.
Build containers run outside the enclave network, which is where the proxy
lives, and they fetch packages directly. Since order 2609-gt7x this is no
longer a certificate question: the proxy presents no certificate of its own to
any client.

@trace spec:proxy-container

#### Scenario: Image build without proxy
- **WHEN** `build-image.sh forge` is run
- **THEN** the build SHALL fetch packages directly from the internet, not through the proxy
- **AND** no `HTTP_PROXY` or `HTTPS_PROXY` environment variables SHALL be set

#### Scenario: Degraded mode (proxy unavailable)
- **WHEN** the proxy fails to start during infrastructure setup
- **THEN** forge image builds SHALL still succeed (they bypass the proxy)
- **AND** the tray SHALL notify the user of degraded mode

### Requirement: CA chain injection into forge containers
<!-- req-id: db8f87ba -->
Runtime containers (forge, terminal) SHALL have the ephemeral CA chain bind-mounted once. The shared rootless initializer SHALL incorporate it into the image's system-default bundle before clients start. This enables these containers to verify enclave-local HTTPS services whose leaves the enclave CA signs, without per-client CA path overrides. The injection is unchanged by order 2609-gt7x; the proxy no longer presents certificates signed by this chain.

@trace spec:proxy-container

#### Injection mechanism
| Mount/Image path | Value | Consumer |
|------------------|-------|----------|
| Bind mount | `ca-chain.crt` -> `/run/tillandsias/ca-chain.crt:ro` | Shared initializer |
| Immutable image path | `/usr/local/share/tillandsias/vendor-ca-bundle.crt` | Shared initializer |
| Fedora system-default bundle | `/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem` -> `/run/tillandsias/ca-bundle.crt` | Git, curl, Node system-CA mode, Python/Requests |

#### Scenario: Forge container trusts the enclave CA
- **WHEN** a forge container is launched
- **THEN** the launcher SHALL add only the CA chain bind-mount
- **AND** `lib-common.sh` SHALL initialize the system-default bundle atomically
- **AND** tools inside the container SHALL be able to verify certificates signed by the ephemeral intermediate CA

### Requirement: Proxy container lifecycle management
<!-- req-id: c92d3ee8 -->
The proxy container SHALL be started automatically as part of infrastructure setup (before any forge containers). It SHALL be shared across all projects. It SHALL be version-checked and auto-restarted if running a stale image version. It SHALL be stopped on application exit.

@trace spec:proxy-container

#### Scenario: Proxy auto-start on infrastructure setup
- **WHEN** `ensure_infrastructure_ready` is called and the proxy is not running
- **THEN** the system SHALL build the proxy image if absent
- **AND** start the proxy container with no CA certificate, key or secret mounted
- **AND** the proxy entrypoint SHALL generate its throwaway listener pair before squid starts
- **AND** connect it to both the enclave network (alias `proxy`) and the default podman network

#### Scenario: Proxy version check on startup
- **WHEN** a proxy container is already running
- **THEN** the system SHALL inspect its image tag
- **AND** if the tag does not match the current `proxy_image_tag()`, stop and restart with the correct version

#### Scenario: Proxy stop on app exit
- **WHEN** the Tillandsias application exits
- **THEN** the system SHALL stop the proxy container

### Requirement: Proxy request telemetry
<!-- req-id: 253d862e -->
All proxy requests SHALL be logged to the `--log-proxy` accountability window. Logs SHALL include domain, request size, and allow/deny status. No request content or credentials SHALL appear in logs; `strip_query_terms on` SHALL keep query strings of plain-HTTP requests out of the access log. Squid access logs go to stdout, cache logs to stderr, for container log capture. There is no cache hit/miss field, because there is no cache.

@trace spec:proxy-container

#### Scenario: Allowed request logged
- **WHEN** a request to an allowlisted domain is proxied
- **THEN** the system SHALL log `[proxy] ALLOW <domain> (<size>)` with `@trace spec:proxy-container`

#### Scenario: Denied request logged prominently
- **WHEN** a request to a non-allowlisted domain is denied
- **THEN** the system SHALL log `[proxy] DENY <domain>` with `@trace spec:proxy-container`
- **AND** the log entry SHALL be at WARN level for visibility
