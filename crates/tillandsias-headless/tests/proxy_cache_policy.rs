//! Static semantic checks for the Squid 6 egress policy: NO cache and NO TLS
//! interception (order 2609-gt7x, operator ruling 2026-12-05).
//!
//! The proxy is the enclave's egress allowlist / tier gate and the
//! `*.localhost` forwarder. It peeks at the ClientHello, then splices or
//! terminates; it never bumps, mints no certificates, stores nothing, and
//! holds no enclave CA material. These tests are the inverse of the selective
//! HTTPS-cache policy they replace: each one fails if caching or interception
//! comes back. The file keeps its name because gates and ledgers cite it.
//!
//! The forge test host does not carry Squid or Podman, so these tests parse the
//! shipped configuration directly. Runtime `squid -k parse` remains a separate
//! mutable-host gate (`scripts/lua/test-proxy-tier-ports-live.lua`).
//!
//! @trace spec:proxy-container, spec:security-privacy-isolation

use std::fs;
use std::path::Path;

fn repo_file(relative: &str) -> String {
    // Runtime read (1590-j20f, 1610-d6ra): a compile-time env! path names the
    // checkout that compiled this binary, which a shared target may reuse.
    let repo_root = Path::new(
        &std::env::var("CARGO_MANIFEST_DIR").expect("cargo test sets CARGO_MANIFEST_DIR"),
    )
    .join("../..");
    fs::read_to_string(repo_root.join(relative))
        .unwrap_or_else(|error| panic!("failed to read {relative}: {error}"))
}

fn active_lines(config: &str) -> Vec<&str> {
    config
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty() && !line.starts_with('#'))
        .collect()
}

/// Every config file Squid loads: the main file and the generated include.
fn all_active_config() -> String {
    let mut out = active_lines(&repo_file("images/proxy/squid.conf")).join("\n");
    out.push('\n');
    out.push_str(&active_lines(&repo_file("images/proxy/tier-ports.conf")).join("\n"));
    out
}

#[test]
fn nothing_is_bumped_every_connection_is_peeked_then_spliced_or_terminated() {
    let config = repo_file("images/proxy/squid.conf");
    let active = active_lines(&config);

    let bump_rules: Vec<_> = active
        .iter()
        .copied()
        .filter(|line| line.starts_with("ssl_bump "))
        .collect();
    assert_eq!(
        bump_rules,
        ["ssl_bump peek ssl_bump_step1", "ssl_bump splice all"],
        "squid.conf must peek at step 1 and splice everything else: no bump rule"
    );
    assert!(
        active.contains(&"acl ssl_bump_step1 at_step SslBump1"),
        "the peek action must be guarded by Squid's SslBump1 at_step ACL"
    );

    // The tier include sits between the peek and the splice, and may only
    // terminate.
    let peek = config
        .find("\nssl_bump peek ssl_bump_step1")
        .expect("the step-1 peek");
    let include = config
        .find("\ninclude /etc/squid/tier-ports.conf")
        .expect("the tier-ports include");
    let splice = config
        .find("\nssl_bump splice all")
        .expect("the splice-all rule");
    assert!(
        peek < include && include < splice,
        "order must be peek, tier include, splice all"
    );
    let tiers = repo_file("images/proxy/tier-ports.conf");
    let tier_rules: Vec<_> = active_lines(&tiers)
        .into_iter()
        .filter(|line| line.starts_with("ssl_bump "))
        .collect();
    assert!(!tier_rules.is_empty(), "the tier ports terminate on SNI");
    for rule in tier_rules {
        assert!(
            rule.starts_with("ssl_bump terminate on_tier_"),
            "a tier port may only terminate, never bump or stare: {rule}"
        );
    }

    // No ACL, in either file, names an intercepted host.
    let all = all_active_config();
    for forbidden in [
        "ssl_bump bump",
        "ssl_bump stare",
        "ssl_bump peek all",
        "ssl_bump server-first",
        "ssl_bump client-first",
        "github_release_assets",
        "release-assets.githubusercontent.com",
    ] {
        assert!(
            !all.contains(forbidden),
            "TLS interception is retired (2609-gt7x); found active: {forbidden}"
        );
    }
}

#[test]
fn the_proxy_mints_no_certificates_and_holds_no_enclave_ca() {
    let all = all_active_config();

    for forbidden in [
        // The certificate generator and its database.
        "sslcrtd_program",
        "sslcrtd_children",
        "security_file_certgen",
        "ssl_db",
        "generate-host-certificates=on",
        "dynamic_cert_mem_cache_size",
        // The enclave CA, which the proxy used to sign with.
        "intermediate.crt",
        "intermediate.key",
        "/etc/squid/certs",
        "/run/secrets",
        // No TLS of its own towards origins, verified or otherwise.
        "tls_outgoing_options",
        "DONT_VERIFY_PEER",
        "DONT_VERIFY_DOMAIN",
        "sslproxy_cert_error",
    ] {
        assert!(
            !all.contains(forbidden),
            "the proxy must not mint, verify or hold CA material; found active: {forbidden}"
        );
    }

    // Every ssl-bump listener names the throwaway pair and turns minting off.
    let joined = all.replace("\\\n", " ");
    let listeners: Vec<_> = joined
        .lines()
        .filter(|line| line.starts_with("http_port "))
        .collect();
    assert_eq!(listeners.len(), 8, "the two base ports and six tier ports");
    for listener in listeners {
        assert!(
            listener.contains("tls-cert=/var/run/squid/listener.crt")
                && listener.contains("tls-key=/var/run/squid/listener.key")
                && listener.contains("generate-host-certificates=off"),
            "listener must use the throwaway pair with minting off: {listener}"
        );
    }

    // The entrypoint makes that pair itself and reads no delivered secret.
    let entrypoint = repo_file("images/proxy/entrypoint.sh");
    let entry_active = active_lines(&entrypoint).join("\n");
    assert!(
        entry_active.contains("openssl req -x509")
            && entry_active.contains("umask 077")
            && entry_active.contains("listener.key"),
        "the entrypoint must generate the throwaway listener pair, owner-only"
    );
    for forbidden in [
        "/run/secrets",
        "tillandsias-ca",
        "intermediate.",
        "security_file_certgen",
        "ssl_db",
        "squid -z",
    ] {
        assert!(
            !entry_active.contains(forbidden),
            "the entrypoint must not consume CA material or initialise a cache: {forbidden}"
        );
    }
    let generate = entrypoint
        .find("openssl req -x509")
        .expect("listener generation");
    let parse = entrypoint.find("\nsquid -k parse").expect("parser gate");
    assert!(
        generate < parse,
        "the listener pair must exist before squid parses the config that names it"
    );
}

#[test]
fn signed_url_logs_fail_closed_and_squid_is_parsed_before_it_serves() {
    let config = repo_file("images/proxy/squid.conf");
    let active = active_lines(&config).join("\n");

    assert!(
        active.lines().any(|line| line == "strip_query_terms on"),
        "signed query terms must stay out of access logs"
    );

    // ORDER 1022-px54. This asserted the literal `exec squid -N` and had been
    // red on the trunk since 7292b097b (767-es4w), which changed the launch to
    // `exec /usr/local/bin/squid-supervisor squid squid -N` so a mid-service
    // crash is counted and restarted instead of leaving the container
    // Exited(139) with nothing watching. The test's INTENT — the parser gate
    // runs before Squid serves — was never broken; only the string drifted.
    //
    // PARSE-BEFORE-SERVE HOLDS END-TO-END, which the packet left open and this
    // comment settles. The supervisor relaunches on crash with `"$@" &` and does
    // NOT re-run `squid -k parse`. That is correct rather than a gap: the parse
    // happens in the entrypoint BEFORE the supervisor is exec'd, so it precedes
    // every Squid launch in the container's life, restarts included, and the
    // config is immutable for that lifetime — a restart has nothing new to
    // validate. The property would only break if the config could change at
    // runtime, which would make a restart serve unvalidated syntax; if a reload
    // or a live config mount is ever added, this is the assertion to revisit.
    //
    // ASSERTING THE SUPERVISOR, NOT JUST `squid -N`. Matching the bare launch
    // string would also pass for a future `exec squid -N` that dropped the
    // supervisor entirely — silently undoing 767-es4w and restoring the
    // uncounted-crash state it was written to end. Pinning the supervised form
    // costs nothing and catches that.
    let entrypoint = repo_file("images/proxy/entrypoint.sh");
    let parse = entrypoint
        .find("squid -k parse")
        .expect("runtime Squid parser gate");
    let launch = entrypoint
        .find("exec /usr/local/bin/squid-supervisor")
        .expect("Squid must be launched under squid-supervisor (767-es4w)");
    assert!(
        parse < launch,
        "the runtime parser gate must run before Squid starts serving"
    );
    let launch_line = entrypoint[launch..]
        .lines()
        .next()
        .expect("supervisor launch line");
    assert!(
        launch_line.trim_end().ends_with("squid -N"),
        "the supervisor must still launch Squid in no-daemon mode; got {launch_line:?}"
    );
}

#[test]
fn nothing_is_cached() {
    let config = repo_file("images/proxy/squid.conf");
    let active = active_lines(&config);

    assert!(
        active.contains(&"cache deny all"),
        "the proxy must refuse to store any response"
    );
    let all = all_active_config();
    for forbidden in [
        "cache_dir",
        "maximum_object_size",
        "refresh_pattern",
        "cache allow",
        "/var/spool/squid",
        "override-expire",
        "ignore-no-store",
        "ignore-private",
        "ignore-reload",
        "store_id_program",
        "url_rewrite_program",
    ] {
        assert!(
            !all.contains(forbidden),
            "caching is retired (2609-gt7x); found active: {forbidden}"
        );
    }

    // `cache_peer` is Squid's name for an upstream proxy, not a cache: the
    // *.localhost forwarder to the router stays.
    assert!(
        active
            .iter()
            .any(|line| line.starts_with("cache_peer router parent 8080 ")),
        "the *.localhost router forwarder must remain"
    );
    assert!(active.contains(&"never_direct allow localhost_subdomain"));
}
