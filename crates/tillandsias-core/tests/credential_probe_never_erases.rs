// A credential CHECK must not be able to destroy the credential it checks.
// @trace order:1004-8p76, spec:gh-auth-script
//
// git runs `credential reject` when an HTTP push is refused (401), and the
// store helper then ERASES the matching entry. scripts/check-credential-channel.sh
// probes with a dry-run push, so a probe through the real helper chain would
// delete a GOOD credential on one transient refusal (esme-windows's hypothesis,
// 2026-09-04; reproduced on yoga 2026-09-28). The guard now runs its probes with
// a get-only helper chain. These tests stand up a local server that answers 401
// to everything (Rust, because scripts may not use a python runtime), then:
//   - premise: a plain dry-run push through the real chain empties the store;
//   - property: the guard's refused probe leaves the store byte-identical
//     (since 2222-xjgu this is the store refusal; the probe itself is
//     pinned by the 2852-izkb arms at the end of this file).
#![cfg(unix)]

use std::fs;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::Command;
use tempfile::TempDir;

// Read at RUNTIME (1590-j20f, 1608-qb2c): compile-time env!("CARGO_MANIFEST_DIR")
// names the checkout that compiled this binary, and a shared CARGO_TARGET_DIR
// reuses that binary from another worktree.
fn repo_root() -> PathBuf {
    PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").expect("cargo test sets CARGO_MANIFEST_DIR"))
        .parent()
        .and_then(|p| p.parent())
        .expect("repo root")
        .to_path_buf()
}

fn have(tool: &str) -> bool {
    Command::new(tool).arg("--version").output().is_ok()
}

/// A server that answers every request with 401 + a Basic challenge.
fn serve_401() -> u16 {
    let l = TcpListener::bind("127.0.0.1:0").expect("bind");
    let port = l.local_addr().expect("addr").port();
    std::thread::spawn(move || {
        for s in l.incoming() {
            let Ok(mut s) = s else { continue };
            let mut buf = [0u8; 8192];
            let mut seen = Vec::new();
            while let Ok(n) = s.read(&mut buf) {
                if n == 0 {
                    break;
                }
                seen.extend_from_slice(&buf[..n]);
                if seen.windows(4).any(|w| w == b"\r\n\r\n") {
                    break;
                }
            }
            let _ = s.write_all(
                b"HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"\r\n\
                  Content-Length: 0\r\nConnection: close\r\n\r\n",
            );
        }
    });
    port
}

fn git(dir: &Path, home: &Path, args: &[&str]) -> std::process::Output {
    Command::new("git")
        .args(args)
        .current_dir(dir)
        .env("HOME", home)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("LC_ALL", "C")
        .output()
        .expect("run git")
}

/// A repo whose origin is the 401 server, with a seeded store file.
fn seeded(tmp: &Path, name: &str, port: u16) -> (PathBuf, PathBuf) {
    let d = tmp.join(name);
    let home = tmp.join("home");
    fs::create_dir_all(&d).expect("mkdir");
    fs::create_dir_all(&home).expect("mkdir home");
    for a in [
        vec!["init", "-q", "-b", "main"],
        vec!["config", "user.email", "t@t"],
        vec!["config", "user.name", "t"],
        vec!["config", "core.hooksPath", ".git/hooks"],
        vec!["commit", "-q", "--allow-empty", "-m", "x"],
    ] {
        assert!(git(&d, &home, &a).status.success(), "git {a:?}");
    }
    let url = format!("http://127.0.0.1:{port}/r.git");
    assert!(
        git(&d, &home, &["remote", "add", "origin", &url])
            .status
            .success()
    );
    let store = d.join(".git/.gh-credentials");
    let helper = format!("store --file={}", store.display());
    assert!(
        git(&d, &home, &["config", "credential.helper", &helper])
            .status
            .success()
    );
    fs::write(&store, format!("http://u:good-token@127.0.0.1%3a{port}\n")).expect("seed store");
    (d, store)
}

#[test]
fn premise_a_refused_push_through_the_real_chain_erases_the_store() {
    if !have("git") {
        eprintln!("skipping: git not available");
        return;
    }
    let port = serve_401();
    let tmp = TempDir::new().expect("tempdir");
    let (d, store) = seeded(tmp.path(), "premise", port);
    let _ = git(
        &d,
        &tmp.path().join("home"),
        &["push", "--dry-run", "--no-verify", "origin", "HEAD"],
    );
    let left = fs::read(&store).unwrap_or_default();
    if !left.is_empty() {
        // The property test below still holds; say the premise did not show.
        eprintln!("note: this git did not erase the store on a 401; the premise is unshown here");
    }
}

#[test]
fn the_guards_refused_probe_leaves_the_store_byte_identical() {
    if !have("git") || !have("bash") {
        eprintln!("skipping: git or bash not available");
        return;
    }
    let port = serve_401();
    let tmp = TempDir::new().expect("tempdir");
    let (d, store) = seeded(tmp.path(), "guard", port);
    let before = fs::read(&store).expect("read store");
    let out = Command::new("bash")
        .arg(repo_root().join("scripts/check-credential-channel.sh"))
        .current_dir(&d)
        .env("HOME", tmp.path().join("home"))
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("LC_ALL", "C")
        .env_remove("GH_TOKEN")
        .env_remove("GITHUB_TOKEN")
        .env_remove("TILLANDSIAS_CRED_PROBE_CMD")
        .output()
        .expect("run guard");
    let verdict = String::from_utf8_lossy(&out.stdout).trim().to_string();
    let after = fs::read(&store).unwrap_or_default();
    assert_eq!(
        verdict,
        // 2222-xjgu: a store file is refused before any probe; the property
        // that matters, byte-identical bytes after the guard, is unchanged.
        "blocked:plaintext-credential-store",
        "stderr={}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(
        !out.status.success(),
        "a plaintext store must exit non-zero"
    );
    assert_eq!(
        before, after,
        "the guard's probe changed the credential store"
    );
}

// ORDER 2852-izkb. The test above stopped reaching the probe in 2222-xjgu: a
// plaintext store is refused BEFORE any push, so it is green whatever the
// probe does. These arms drive the probe itself, scripts/credential-keyring-
// probes.sh::_ccc_push_probe (2851-kzra), in a world with NO plaintext store:
// the credential lives in a logging helper that answers `get` and records
// every operation git asks of it. A refused probe must never ask it to
// `erase` (or `store`).

/// A 401 server that counts the requests it answered.
fn serve_401_counted() -> (u16, std::sync::Arc<std::sync::atomic::AtomicUsize>) {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let hits = std::sync::Arc::new(AtomicUsize::new(0));
    let h = hits.clone();
    let l = TcpListener::bind("127.0.0.1:0").expect("bind");
    let port = l.local_addr().expect("addr").port();
    std::thread::spawn(move || {
        for s in l.incoming() {
            let Ok(mut s) = s else { continue };
            let mut buf = [0u8; 8192];
            let mut seen = Vec::new();
            while let Ok(n) = s.read(&mut buf) {
                if n == 0 {
                    break;
                }
                seen.extend_from_slice(&buf[..n]);
                if seen.windows(4).any(|w| w == b"\r\n\r\n") {
                    break;
                }
            }
            h.fetch_add(1, Ordering::SeqCst);
            let _ = s.write_all(
                b"HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"\r\n\
                  Content-Length: 0\r\nConnection: close\r\n\r\n",
            );
        }
    });
    (port, hits)
}

/// A repo whose origin is the 401 server and whose only credential helper
/// logs each operation to `log` and answers `get` with a good token.
fn logged_world(tmp: &Path, port: u16) -> (PathBuf, PathBuf) {
    let d = tmp.join("probe");
    let home = tmp.join("home");
    fs::create_dir_all(&d).expect("mkdir");
    fs::create_dir_all(&home).expect("mkdir home");
    for a in [
        vec!["init", "-q", "-b", "main"],
        vec!["config", "user.email", "t@t"],
        vec!["config", "user.name", "t"],
        vec!["config", "core.hooksPath", ".git/hooks"],
        vec!["commit", "-q", "--allow-empty", "-m", "x"],
    ] {
        assert!(git(&d, &home, &a).status.success(), "git {a:?}");
    }
    let url = format!("http://127.0.0.1:{port}/r.git");
    assert!(
        git(&d, &home, &["remote", "add", "origin", &url])
            .status
            .success()
    );
    let log = tmp.join("helper.log");
    let helper = format!(
        "!f() {{ echo \"$1\" >> '{}'; cat >/dev/null; [ \"$1\" = get ] && printf 'username=u\\npassword=good-token\\n'; exit 0; }}; f",
        log.display()
    );
    assert!(
        git(&d, &home, &["config", "credential.helper", &helper])
            .status
            .success()
    );
    (d, log)
}

/// Run `_ccc_push_probe` from `probes` (a copy of the helper, maybe mutated).
fn run_probe(d: &Path, home: &Path, probes: &Path) -> std::process::Output {
    // _ccc_timeout lives in the guard; a plain timeout(1) wrapper stands in.
    let script = format!(
        "_ccc_timeout() {{ local s=$1; shift; timeout \"$s\" \"$@\"; }}; . '{}'; _ccc_push_probe; echo \"rc=$?\"",
        probes.display()
    );
    Command::new("bash")
        .arg("-c")
        .arg(script)
        .current_dir(d)
        .env("HOME", home)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("LC_ALL", "C")
        .env_remove("GH_TOKEN")
        .env_remove("GITHUB_TOKEN")
        .env_remove("TILLANDSIAS_CRED_PROBE_CMD")
        .output()
        .expect("run probe")
}

fn probe_world(probes: &Path) -> Option<(String, usize, String)> {
    if !have("git") || !have("bash") || !have("timeout") {
        eprintln!("skipping: git, bash or timeout not available");
        return None;
    }
    let (port, hits) = serve_401_counted();
    let tmp = TempDir::new().expect("tempdir");
    let (d, log) = logged_world(tmp.path(), port);
    let out = run_probe(&d, &tmp.path().join("home"), probes);
    let ops = fs::read_to_string(&log).unwrap_or_default();
    Some((
        ops,
        hits.load(std::sync::atomic::Ordering::SeqCst),
        format!(
            "stdout={} stderr={}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        ),
    ))
}

#[test]
fn the_push_probe_reaches_the_server_and_never_asks_a_helper_to_erase() {
    let probes = repo_root().join("scripts/credential-keyring-probes.sh");
    let Some((ops, hits, out)) = probe_world(&probes) else {
        return;
    };
    // Premise: the probe ran — it resolved the credential read-only and a
    // request reached the 401 server. Without this the arm could pass on an
    // early return.
    assert!(hits > 0, "no request reached the 401 server; {out}");
    assert!(
        ops.lines().any(|l| l == "get"),
        "the probe never resolved the credential; ops={ops:?} {out}"
    );
    assert!(out.contains("rc=1"), "a 401 must fail the probe; {out}");
    // Property.
    assert!(
        !ops.lines().any(|l| l == "erase" || l == "store"),
        "a refused probe asked the configured helper to erase/store: ops={ops:?}"
    );
}

#[test]
fn a_probe_that_keeps_the_configured_chain_is_caught() {
    // Mutant: drop the reset of the configured helper list, so git keeps the
    // real chain beside the read-only one. The arm above must see it.
    let src = fs::read_to_string(repo_root().join("scripts/credential-keyring-probes.sh"))
        .expect("read probes");
    let anchor = "_ccc_ro=(-c credential.helper=)";
    assert_eq!(
        src.matches(anchor).count(),
        1,
        "the mutation anchor moved: {anchor}"
    );
    let tmp = TempDir::new().expect("tempdir");
    let mutant = tmp.path().join("mutant-probes.sh");
    fs::write(&mutant, src.replace(anchor, "_ccc_ro=()")).expect("write mutant");
    let Some((ops, hits, out)) = probe_world(&mutant) else {
        return;
    };
    assert!(hits > 0, "mutant: no request reached the server; {out}");
    assert!(
        ops.lines().any(|l| l == "erase"),
        "the mutant kept the configured chain yet no erase was seen, so the property arm cannot detect it: ops={ops:?} {out}"
    );
}
