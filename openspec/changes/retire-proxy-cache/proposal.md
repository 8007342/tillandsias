# Proposal — retire the proxy cache and its TLS interception

@trace order:2609-gt7x, spec:proxy-container, spec:transparent-https-caching, spec:squid-proxy-integration, spec:podman-secrets-integration

## Operator ruling (2026-12-05, verbatim)

> We do want our local certificate chain for the local web servers to use HTTPS, and every local connection to our sockets should be secured, so only remove the squid and its cache certificates, and leave the rest of the certificate chain untouched.

The ruling has two halves and this change carries both. The "remove" half is
squid's cache and the certificates squid held for it. The "keep" half is
everything else in the local certificate chain, and it is pinned as a
requirement (`transparent-https-caching`, "The local certificate chain is kept
when the proxy stops intercepting"), not left as prose.

## Why

Audit on host memo, 2026-12-05, measured on the live proxy:

- 1346 `TCP_TUNNEL`, 9 `TCP_MISS`, 0 hits in about 62 minutes. The cache served
  nothing.
- In real use it could not. The one bumped host was
  `release-assets.githubusercontent.com`. GitHub's signed release-asset URLs
  rotate about every 120 s and the signed query is part of the cache key, so two
  independently resolved downloads of the same asset never share a key. Only a
  byte-identical final URL reused inside its lifetime hits (yoga measured one
  `TCP_MEM_HIT` that way at v56.12.5.1, on 594-b4qq). Normalising the key with
  StoreID was rejected by the operator earlier the same day ("standard HTTP
  caching only"): 594-b4qq was closed and 2597-x7gq made obsolete.
- The cache was not persistent. `proxy-container` claimed "a bounded 4GiB disk
  cache stored in a persistent volume"; no mount backed `/var/spool/squid`, so
  the store died with each container.
- The bump broke a real client. lemond's downloader in the inference container
  failed with curl error 60 because it did not trust the proxy-minted leaf
  (recorded on 2555-xx2m).
- Bumping and holding a CA key in the proxy has a cost history: the 2026-06/07
  bump-all fixes; Node and Go trust work (orders 486, 525, 627-k4mz); the CA key
  found world-readable (755-qcxh, 772-shi9, 791-swxt); and 2586-kty9, where the
  proxy cannot restart after the CA-key secret is lost.

One thing the audit does NOT show: the squid SIGSEGVs (767-es4w, 782-9jfg) are
not attributable to caching. This change is not claimed as their fix.

## What changes

Removed:

1. Squid's only TLS interception, the `ssl_bump bump` of
   `release-assets.githubusercontent.com`. After the step-1 SNI peek every
   connection is spliced end to end, or terminated by a tier port when the SNI
   is outside the tier.
2. Squid's cache store: `cache_dir`, `refresh_pattern`, `squid -z`,
   `sslcrtd_program` and its `ssl_db`. The config says `cache deny all`.
3. Delivery of the enclave CA certificate and private key to the proxy
   container. The `ssl-bump` listeners still need a certificate for Squid to
   parse them (they are what makes the SNI peek and the tier `terminate`
   possible), so the proxy entrypoint generates a throwaway self-signed pair at
   every start. Nothing trusts it and a spliced client never sees it.
4. `tls_outgoing_options`: the proxy originates no TLS of its own, so origin
   verification is the client's, end to end.

Kept, untouched:

- The enclave CA and its rotation.
- Vault's TLS leaf signed by the enclave CA, and `VAULT_CACERT` verification in
  every client.
- The git mirror's `ca-trust` directory and its rotation watcher.
- The preview CA that signs leaves for the local HTTPS web servers.
- The forge system-trust composition (vendor roots plus the runtime CA at the
  distribution's default path).
- The inference image's CA injection.
- The allowlist and tier gating, `TCP_RESET` denies on the strict port, and the
  `*.localhost` `cache_peer` forwarding to the router. (`cache_peer` is Squid's
  word for an upstream proxy. It is routing, not caching.)

## Spec impact

| capability | delta |
|---|---|
| `transparent-https-caching` | REMOVED 49ce05dd, 254c9eee. MODIFIED b036cfc1 (key confidentiality stays; the proxy is no longer a holder). RENAMED and MODIFIED 7bc09274 (the trusted CA is the enclave CA, not a "proxy CA"). ADDED 51b6ce6d (the kept chain). |
| `proxy-container` | REMOVED ea5f7215, 264e3f3a, cf4a2b9c, 7fdd474c. ADDED 4d94694b (no store), 0513fef4 (peek, then splice or terminate), bcc07437 (no enclave CA material; throwaway listener pair). MODIFIED 14883356, 25da0ed6, e830edd8, db8f87ba, c92d3ee8, 253d862e. |
| `squid-proxy-integration` | MODIFIED 38b053b4 (no "cache policy"). |
| `podman-secrets-integration` | MODIFIED 54790a9e (the proxy receives no CA secret); the secret-names registry rows for `tillandsias-ca-cert` and `tillandsias-ca-key` drop `proxy` as a consumer. |

A changed obligation gets a tombstone and a new identifier; a refinement keeps
its identifier (operator rule, 2026-09-03). The four removed `proxy-container`
requirements stated obligations that no longer hold, so they are removed and
replaced by new ones rather than reworded under the old ids.

The capability name `transparent-https-caching` is now a misnomer: what remains
in it is CA key confidentiality and runtime CA trust. It stays `active` under
its current name in this change, because code and litmus `@trace` annotations
and the litmus registry name it. Renaming it is a separate, mechanical change.

## Out of scope

- Any change to the enclave CA, Vault TLS, the preview CA or client trust.
- Bringing local hops that are plaintext today under the chain. The ruling
  states the direction; this change removes nothing that secures a local
  connection and adds no new TLS listener.
- The squid SIGSEGVs (767-es4w, 782-9jfg).
