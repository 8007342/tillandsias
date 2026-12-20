# Tasks — retire-proxy-cache

Order 2609-gt7x. Each closure is written to fail on the 2026-12-05 pre-change tree.

- [ ] 1.1 `images/proxy/squid.conf` and `images/proxy/tier-ports.conf` carry no `ssl_bump bump`, no `cache_dir`, no `refresh_pattern`, no `sslcrtd_program`, no `tls_outgoing_options`; `cache deny all` is present; `squid -k parse` exits 0 on the built image [2609-gt7x]
- [ ] 1.2 `images/proxy/entrypoint.sh` generates the throwaway listener pair before the first squid invocation and runs no `squid -z` and no `ssl_db` initialisation [2609-gt7x]
- [ ] 1.3 The proxy launch passes neither the enclave CA certificate nor its key: no `tillandsias-ca-key` or `intermediate.*` mount in the proxy run args [2609-gt7x]
- [ ] 2.1 The proxy litmus and the `proxy_cache_policy` test are rewritten to refuse a bump rule, a cache store, and a CA mount on the proxy; they are red on the pre-change tree [2609-gt7x]
- [ ] 2.2 The kept chain is still green: `litmus:forge-runtime-ca-trust`, Vault TLS verification, git mirror `ca-trust`, preview CA [2609-gt7x]
- [ ] 3.1 On memo: Lemonade in the inference container downloads and loads a model through the proxy with no curl 60 [2609-gt7x, 2555-xx2m]
- [ ] 3.2 On memo: a proxy restart succeeds with the CA-key secret absent (the 2586-kty9 condition) [2609-gt7x, 2586-kty9]
- [x] 4.1 Spec deltas written and applied to `openspec/specs/` for the four capabilities, in the same change as the code. Archive this change with `--skip-specs`: the deltas are already in the main specs and would not apply twice [2609-gt7x]
- [x] 4.2 Cheatsheets and docs corrected; `docs/cheatsheets/mitm-proxy-design.md` marked retired [2609-gt7x]
- [x] 4.3 Plan row 2609-gt7x filed; events on 594-b4qq, 2597-x7gq, 2586-kty9, 2555-xx2m [2609-gt7x]
- [ ] 5.1 Follow-up, not this change: rename the capability `transparent-https-caching` to match what it now owns [2609-gt7x]
