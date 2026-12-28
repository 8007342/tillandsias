<!-- @trace spec:proxy-container -->
# proxy-container Specification

<!-- freshness: auditor=linux-memo-fable5 date=2026-12-05 verdict=updated scope=order 2609-gt7x (operator ruling 2026-12-05) — the cache store and the single TLS bump are retired; the proxy holds no enclave CA material; requirements ea5f7215, 264e3f3a, cf4a2b9c and 7fdd474c are tombstoned at the end of Requirements and replaced by 4d94694b, 0513fef4 and bcc07437. Delta: openspec/changes/retire-proxy-cache/ -->

## Status

active

## Purpose

Allowlisting HTTP/HTTPS forward proxy that mediates external traffic from forge
containers. It is Alpine-based with Squid. It is a policy gate and a forwarder:
it enforces the domain allowlist and the egress tiers, and forwards `*.localhost`
to the router. It stores nothing and decrypts nothing. After a step-1 peek at
the TLS ClientHello it splices every connection end to end, or terminates it
when a tier port sees an SNI outside its tier. It holds no enclave CA material.

## Requirements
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

### Requirement: Enclave CA (one self-signed certificate, reused across launches)
<!-- req-id: 14883356 -->
The enclave SHALL have one CA: a single self-signed RSA 2048 certificate, valid for 365 days, with no separate root and no chain. A launch SHALL reuse it. A launch SHALL mint a new certificate and key together only when either is missing, when the two do not match, or when fewer than 60 days of validity remain (1762-bano). The certificate rests on durable disk; where the key lives is spec:tillandsias-vault's (1118-fqfk): never on durable disk in the clear.

Since order 2609-gt7x the proxy is not one of the CA's consumers and receives no CA material.

@trace spec:proxy-container

#### Files
| File | Purpose | Lifetime |
|------|---------|----------|
| `intermediate.crt` | The enclave CA certificate. It is self-signed; the name is historical | Durable, reused until minted again |
| `intermediate.key` | Its private key, mode 0600, never delivered to the proxy | Per spec:tillandsias-vault (1118-fqfk) |
| `ca-trust/intermediate.crt` | A copy of the certificate alone, the only CA file a forge is given | Refreshed whenever the certificate changes |

#### Scenario: A launch reuses a valid CA
- **WHEN** a launch needs the CA, the certificate and key match, and at least 60 days remain
- **THEN** both SHALL be kept unchanged
- **AND** a proxy restart SHALL NOT change them

#### Scenario: A launch replaces a CA that cannot be used
- **WHEN** the certificate or key is missing, they do not match, or fewer than 60 days remain
- **THEN** a new certificate and key SHALL be minted together, valid for 365 days
- **AND** neither SHALL be mounted into the proxy container

#### Scenario: Doubt never replaces a valid CA
- **WHEN** the certificate is still valid and its key is missing only because the keyring could not be asked
- **THEN** the launch SHALL refuse instead of minting (2007-ckun)
- **AND** a certificate and key that cannot be compared SHALL be kept; only a proven mismatch replaces them

#### Scenario: A running tray never swaps the CA
- **WHEN** the CA drops below 60 days while the tray is running
- **THEN** it SHALL be replaced at a later launch, not mid-session, because running containers fixed their trust at start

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

### Requirement: CA certificate injection into forge containers
<!-- req-id: db8f87ba -->
Runtime containers (forge, terminal) SHALL have the directory holding only the enclave CA certificate bind-mounted once, read-only. The shared rootless initializer SHALL incorporate the certificate into the image's system-default bundle before clients start. This enables these containers to verify enclave-local HTTPS services whose leaves the enclave CA signs, without per-client CA path overrides. The injection is unchanged by order 2609-gt7x; the proxy no longer presents certificates signed by this CA.

@trace spec:proxy-container

#### Injection mechanism
| Mount/Image path | Value | Consumer |
|------------------|-------|----------|
| Bind mount | `ca-trust/` -> `/run/tillandsias/ca` (read-only) | Shared initializer |
| Immutable image path | `/usr/local/share/tillandsias/vendor-ca-bundle.crt` | Shared initializer |
| Fedora system-default bundle | `/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem` -> `/run/tillandsias/ca-bundle.crt` | Git, curl, Node system-CA mode, Python/Requests |

#### Scenario: Forge container trusts the enclave CA
- **WHEN** a forge container is launched
- **THEN** the launcher SHALL add only the CA certificate directory bind-mount
- **AND** `lib-common.sh` SHALL initialize the system-default bundle atomically
- **AND** tools inside the container SHALL be able to verify certificates signed by the enclave CA

### Requirement: Generous developer-focused domain allowlist
<!-- req-id: b74fc1ff -->
The proxy SHALL include a built-in allowlist (`images/proxy/allowlist.txt`) covering web, mobile, and cloud development ecosystems. The allowlist SHALL be comprehensive enough that common development workflows (npm install, cargo build, pip install, flutter pub get) work out of the box without configuration. The allowlist applies only to port 3128 (strict).

@trace spec:proxy-container

#### Allowlist categories
| Category | Examples |
|----------|----------|
| Package registries | npmjs.org, crates.io, pypi.org, rubygems.org, pub.dev, nuget.org, maven.org, hex.pm |
| CDNs / package hosting | jsdelivr.net, unpkg.com, esm.sh |
| Language/framework tools | nodejs.org, rustup.rs, go.dev, dart.dev, flutter.dev |
| VCS (git dependencies) | github.com, gitlab.com, bitbucket.org, sr.ht, codeberg.org |
| Cloud SDKs | amazonaws.com, azure.com, googleapis.com, cloudflare.com |
| AI/ML | ollama.com, huggingface.co, openai.com, anthropic.com |
| AI search/tools | exa.ai, tavily.com, serper.dev, brave.com, perplexity.ai |
| Documentation | docs.rs, stackoverflow.com, readthedocs.io, mozilla.org |
| Security/certificates | letsencrypt.org, digicert.com, pki.goog |
| Container/OS | docker.io, ghcr.io, quay.io, fedoraproject.org, alpine-linux.org |

#### Format
One domain per line, prefixed with `.` to match the domain and all subdomains. Subdomain duplicates of already-listed domains MUST NOT appear (squid 6.x treats these as fatal errors).

#### Scenario: npm install works through proxy
- **WHEN** a forge container runs `npm install` with `HTTP_PROXY` pointing to port 3128
- **THEN** all npm registry requests SHALL be allowed and packages SHALL install successfully

#### Scenario: cargo build works through proxy
- **WHEN** a forge container runs `cargo build` with `HTTPS_PROXY` pointing to port 3128
- **THEN** all crates.io requests SHALL be allowed and dependencies SHALL download successfully

#### Scenario: Unknown domain denied with clear message
- **WHEN** a request to an unlisted domain is denied on port 3128
- **THEN** the proxy response SHALL include the blocked domain name for debugging

### Requirement: Proxy container image versioned and built via pipeline
<!-- req-id: 8f9e2bff -->
The proxy container image SHALL be tagged as `tillandsias-proxy:v{FULL_VERSION}` and built via the existing `build-image.sh` pipeline. The image SHALL be Alpine-based with squid + SSL support installed. The Containerfile and configuration SHALL be stored in `images/proxy/`.

@trace spec:proxy-container

#### Scenario: Proxy image build
- **WHEN** `build-image.sh proxy` is run
- **THEN** the system SHALL build `tillandsias-proxy:v{FULL_VERSION}` from `images/proxy/Containerfile`

#### Scenario: Proxy image contents
- **WHEN** the proxy image is built
- **THEN** it SHALL contain: squid (with SSL/ssl-bump support), openssl, bash, ca-certificates
- **AND** it SHALL expose ports 3128 and 3129
- **AND** it SHALL run as non-root user `proxy` (UID 1000)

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

### Requirement: Privacy and identity
<!-- req-id: dd1b6316 -->
The proxy SHALL delete the `Forwarded` (and `X-Forwarded-For`) header from outgoing requests and disable the `Via` header. Origin servers SHALL not be able to determine that requests are proxied or identify the client.

@trace spec:proxy-container

#### Scenario: No forwarding headers
- **WHEN** a request is sent through the proxy to an origin server
- **THEN** the `Forwarded` / `X-Forwarded-For` header SHALL be absent
- **AND** the `Via` header SHALL be absent

### Requirement: Allowlist covers OpenCode's default egress footprint
<!-- req-id: e9f82266 -->

The domain allowlist (`/etc/squid/allowlist.txt`, sourced from `images/proxy/allowlist.txt`) SHALL include every external domain that OpenCode Web reaches in its default configuration. At minimum the allowlist MUST contain `.models.dev` (OpenCode model registry), `.openrouter.ai` (OpenRouter aggregation gateway), and `.helicone.ai` (Helicone telemetry / gateway), in addition to the provider domains already listed (`.anthropic.com`, `.openai.com`, `.together.ai`, `.groq.com`, `.deepseek.com`, `.mistral.ai`, `.fireworks.ai`, `.cerebras.ai`, `.sambanova.ai`, `.huggingface.co`). New providers added to OpenCode MUST have their domains added to the allowlist in the same commit that introduces the provider.

#### Scenario: models.dev is allowed
- **WHEN** a forge container issues `CONNECT models.dev:443` via the proxy
- **THEN** Squid matches `.models.dev` in the allowlist
- **AND** responds with `TCP_TUNNEL/200` (not `TCP_DENIED`)

#### Scenario: OpenRouter is allowed
- **WHEN** a forge container issues `CONNECT openrouter.ai:443` or
  `CONNECT api.openrouter.ai:443`
- **THEN** Squid matches `.openrouter.ai` in the allowlist
- **AND** the CONNECT tunnel is established

### Requirement: Allowlist entries follow Squid 6.x single-entry rule
<!-- req-id: 128cc0ad -->

Every allowlist entry SHALL be listed exactly once and SHALL use the
leading-dot form (`.example.com`). Bare-domain duplicates of an already-listed
subdomain pattern are prohibited because Squid 6.x treats duplicate dstdomain
entries as a fatal startup error.

#### Scenario: Proxy starts with no duplicate dstdomain errors
- **WHEN** the proxy container boots
- **THEN** Squid parses `allowlist.txt` without emitting
  `FATAL: duplicate key "..."` for any entry
- **AND** the proxy listens on port 3128 ready to serve the enclave

#### Scenario: Adding a new provider appends one line
- **WHEN** an engineer adds a new provider to OpenCode's default config
- **THEN** they add one `.provider.example` line to `allowlist.txt`
- **AND** do NOT add a bare `provider.example` alongside
- **AND** the change is reviewed against the existing list to avoid subdomain
  duplicates of already-covered domains

### Requirement: Forward proxy recognises `*.localhost` as enclave-internal
<!-- req-id: 1267df1f -->

The Squid proxy SHALL allow `*.localhost` destinations and forward
them to a sibling reverse-proxy container at `router:80` instead of
attempting external resolution.

This lets forge agents run `curl http://<project>.<service>.localhost/`
through their existing `HTTP_PROXY=http://proxy:3128` and reach
enclave-local services without any client-side configuration.

`*.localhost` MUST never be forwarded externally — by RFC 6761 these
hostnames are loopback-only, and a leak past the proxy to an external
DNS server would itself be a violation. The Squid config MUST contain
both an `acl localhost_subdomain dstdomain .localhost` and a
`cache_peer router parent 80 0` directive (or equivalent), with
`cache_peer_access router allow localhost_subdomain` and
`never_direct allow localhost_subdomain`.

#### Scenario: Forge agent reaches enclave service through proxy
- **WHEN** an agent inside a forge container runs
  `curl http://my-project.flutter.localhost/`
- **THEN** the request SHALL go to `proxy:3128` (forward proxy)
- **AND** Squid SHALL forward the request to `router:80` (reverse
  proxy peer)
- **AND** the router SHALL route to the right container at the right
  internal port
- **AND** the agent SHALL receive the dev server's response

#### Scenario: External `.localhost` resolution attempt is denied
- **WHEN** Squid receives a `.localhost` request and the router peer
  is unreachable
- **THEN** Squid SHALL return an error response, NOT fall through to
  external DNS resolution
- **AND** no `*.localhost` lookup SHALL ever leave the host

### Requirement: NO_PROXY exemptions and the Node egress contract
<!-- req-id: bbe2e7c6 -->

The system MUST inject the same seven proxy variables into every enclave
container, from a SINGLE source of truth, regardless of which builder launches
it.

`main.rs` `const ENCLAVE_NO_PROXY_BASE` is that source for the exemption list;
`main.rs` `fn enclave_no_proxy` appends the enclave subnet to it. Two appliers
consume it — `main.rs` `fn proxy_env_args` (raw `podman run` arguments) and
`main.rs` `fn apply_proxy_env` (the `ContainerSpec` twin) — and they MUST emit
an identical set. That agreement is pinned behaviourally, through the args the
spec actually builds, by
`main.rs` `fn both_proxy_env_appliers_emit_the_same_contract` (order 245 P3);
before it, only `NODE_USE_ENV_PROXY` was pinned across the pair and the other
six could have drifted silently, so a container's egress would have depended on
which builder launched it.

@trace spec:proxy-container, order:245

#### Scenario: An in-enclave HTTPS service is exempt by NAME, not by subnet
- **WHEN** a container reaches an enclave peer over HTTPS by its service DNS
  name — `https://vault:8200`, `https://nix-cache:5000`
- **THEN** that NAME MUST appear in `ENCLAVE_NO_PROXY_BASE`
- **AND** the enclave subnet appended by `enclave_no_proxy` MUST NOT be relied
  on to cover it, because curl matches `no_proxy` against the hostname AS
  WRITTEN and never against the address it resolves to — measured from an
  enclave container on 2026-08-17, where omitting `nix-cache` sent every
  substituter request to squid as a CONNECT and returned
  `curl: (56) Recv failure: Connection reset by peer`

#### Scenario: A non-HTTP transport is deliberately NOT exempt
- **WHEN** a peer's only transport is one that never consults `http_proxy` —
  the git mirror speaks git://, the git wire protocol
- **THEN** its name MUST NOT be added to `ENCLAVE_NO_PROXY_BASE`
- **AND** the absence is deliberate, not an omission (order 659-8faj, measured
  against a black-hole proxy control on 2026-08-10); adding it would widen the
  exemption list for no transport that reads it

#### Scenario: Node egress is routed through the proxy explicitly
- **WHEN** a Node-based agent runs in the enclave
- **THEN** `NODE_USE_ENV_PROXY=1` MUST be set, because Node's global
  fetch/undici does NOT honour `HTTP_PROXY` by default
- **AND** without it a Node agent attempts a DIRECT connection, which the
  `--internal` enclave cannot resolve — the "times out then dies" failure
  observed while curl worked

## Retired Requirements

Retired by order 2609-gt7x on 2026-12-05 (operator ruling; delta in
`openspec/changes/retire-proxy-cache/`). The identifiers are not reused.

<!-- @tombstone obsolete:proxy-container/ea5f7215 "Caching HTTP/HTTPS proxy with ssl-bump MITM architecture" order:2609-gt7x 2026-12-05 replaced-by:4d94694b,0513fef4 -->
<!-- @tombstone obsolete:proxy-container/264e3f3a "SSL bump policy is step-aware and narrowly selective" order:2609-gt7x 2026-12-05 replaced-by:0513fef4 -->
<!-- @tombstone obsolete:proxy-container/cf4a2b9c "Release-asset caching preserves origin semantics" order:2609-gt7x 2026-12-05 replaced-by:none -->
<!-- @tombstone obsolete:proxy-container/7fdd474c "Upstream TLS verification" order:2609-gt7x 2026-12-05 replaced-by:0513fef4 -->

| retired id | requirement | why | replaced by |
|---|---|---|---|
| ea5f7215 | Caching HTTP/HTTPS proxy with ssl-bump MITM architecture | 0 hits in about 62 minutes on memo; the store had no persistent mount | 4d94694b, 0513fef4 |
| 264e3f3a | SSL bump policy is step-aware and narrowly selective | no bump rule is left to scope | 0513fef4 |
| cf4a2b9c | Release-asset caching preserves origin semantics | no cache; signed URLs rotate about every 120 s | none |
| 7fdd474c | Upstream TLS verification | the proxy originates no TLS | 0513fef4 |

## Security implications and trust model

### What the proxy CAN do (architecturally)
- Read SNI from HTTPS ClientHello messages after the step-1 peek
- Block connections to non-allowlisted domains (port 3128) and terminate a
  tier-port connection whose SNI is outside the tier
- See the full URL and body of plain-HTTP requests it forwards

### What the proxy DOES NOT do (current policy)
- Decrypt any TLS connection, for any host
- Mint certificates, or hold the enclave CA certificate or key
- Store any response, on disk or in memory
- Store or exfiltrate credentials

### Trust boundaries
1. **Public origins are verified by the client**: a spliced connection shows
   the client the origin's own certificate, checked against the vendor roots.
   The proxy is not a party to that trust decision.
2. **Forge containers trust the enclave CA for the local chain only**: the CA
   chain is bind-mounted and incorporated into the system-default bundle so
   enclave-local HTTPS services verify. The proxy presents nothing signed by it.
3. **Proxy has no credentials and no CA key**: it cannot authenticate to any
   service on behalf of forge containers, and it cannot mint a certificate any
   client trusts. Its listener pair is throwaway and self-signed.
4. **Image builds are outside the trust boundary**: they fetch packages directly, never through the proxy.

## Sources of Truth

- `cheatsheets/runtime/networking.md` — Networking reference and patterns
- `cheatsheets/runtime/enclave-proxy-patterns.md` — egress patterns; the retired cache and bump are recorded there
- `cheatsheets/web/http.md` — Http reference and patterns
- https://www.squid-cache.org/Doc/config/ssl_bump/ — Squid 6 rule evaluation and actions
- https://www.squid-cache.org/Doc/config/acl/ — `at_step` and `ssl::server_name`
- https://www.squid-cache.org/Doc/config/cache/ — `cache deny all`
- https://www.squid-cache.org/Doc/config/strip_query_terms/ — log-only query privacy

## Litmus Tests

Bind to tests in `openspec/litmus-bindings.yaml`:
- `litmus:enclave-isolation`
- `litmus:proxy-container-shape`
- `cargo test -p tillandsias-headless --test proxy_cache_policy`

Gating points:
- Proxy enforces network isolation; no unauthorized egress
- Deterministic and reproducible: test results do not depend on prior state
- Falsifiable: failure modes (leaked state, persistence) are detectable

## Observability

Annotations referencing this spec can be found by:
```bash
grep -rn "@trace spec:proxy-container" src-tauri/ scripts/ crates/ images/ --include="*.rs" --include="*.sh"
```
