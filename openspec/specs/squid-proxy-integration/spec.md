# squid-proxy-integration Specification

@trace spec:squid-proxy-integration

## Status

active

## Requirements

### Requirement: Runtime traffic uses the Squid proxy policy
<!-- req-id: 38b053b4 -->

Forge and runtime containers MUST route configured HTTP/HTTPS traffic through the Squid proxy so allowlists, egress tiers, and localhost peer routing are enforced consistently. Squid is a policy gate and a forwarder only: it MUST NOT cache responses and MUST NOT decrypt TLS (order 2609-gt7x).

#### Scenario: Localhost service request stays inside enclave

- **WHEN** a forge process requests a `*.localhost` service URL through the configured proxy
- **THEN** Squid MUST route it to the internal router peer
- **AND** it MUST NOT resolve the name through public DNS

#### Scenario: An allowed HTTPS request is tunneled, not intercepted

- **WHEN** a forge process issues `CONNECT` to an allowlisted HTTPS host through the configured proxy
- **THEN** Squid MUST splice the connection after reading the SNI
- **AND** the access log MUST record it as `TCP_TUNNEL`

## Sources of Truth

- `cheatsheets/runtime/squid-cache-peer-routing.md` - Squid peer routing rules
- `cheatsheets/runtime/networking.md` - Network boundary context

