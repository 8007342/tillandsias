// @trace spec:fleet-vpn, order:3009-tau8
//! `tillandsias --mesh-login` / `--mesh-logout` / `--mesh-status`.
//!
//! Joins this host to the fleet's Cloudflare Mesh as one node, prompting only
//! for the node token (operator direction 2026-12-20, via the coordinator).
//!
//! Shape (spec: the --mesh-login requirement of cloudflare-login-and-fleet-vpn):
//! - the node runs in its OWN network namespace, a pod named
//!   [`MESH_POD`] on the enclave egress network, never the router's;
//! - a firewall is written into that namespace BEFORE the node starts and is
//!   read back after enrolment;
//! - the token is read with echo off, stored only in Vault at
//!   [`MESH_NODE_PATH`], and reaches the node through a podman secret that
//!   exists only while the node container is created;
//! - no listener, no certificate, no sudo, no host change.
//!
//! Every side effect goes through [`MeshHost`], so the tests run the whole
//! flow against a recording fake.

use serde_json::{Value, json};
use std::io::Write;

pub(crate) const MESH_NODE_PATH: &str = "secret/cloudflare/mesh-node";
pub(crate) const MESH_POD: &str = "tillandsias-mesh";
pub(crate) const MESH_CONTAINER: &str = "tillandsias-warp";
pub(crate) const MESH_VOLUME: &str = "tillandsias-mesh-state";
pub(crate) const MESH_SECRET: &str = "tillandsias-mesh-node-token";
pub(crate) const MESH_EGRESS_NET: &str = "tillandsias-egress";
pub(crate) const MESH_LINK_PORT: u16 = 48650;
/// Where a Mesh node is added in the Cloudflare One dashboard.
pub(crate) const ADD_NODE_URL: &str =
    "https://one.dash.cloudflare.com/?to=/:account/networks/connectors/cloudflare-mesh";
/// The image's terms, for the operator to read before accepting them.
pub(crate) const IMAGE_TERMS_URL: &str = "https://hub.docker.com/r/cloudflare/mesh";
/// The `cloudflare/mesh` image pinned by digest. The operator accepted its
/// licence on 2026-12-20 ("Yes, we want to use the cloudflare image and
/// accept its license"); pulled on yoga 2026-12-20T21:03Z, image created
/// 2026-10-20. An empty pin refuses rather than pulling `latest`.
pub(crate) const MESH_IMAGE_PIN: &str = "docker.io/cloudflare/mesh@sha256:1c135f07ddac619562f45da5816b25d3ac7663a491c2a065bd83c005007dec5e";
/// The Mesh address range.
const MESH_V4: (u32, u32) = (0x6460_0000, 0xfff0_0000); // 100.96.0.0/12

/// Every side effect of the mesh commands.
pub(crate) trait MeshHost {
    fn vault_read(&self, path: &str) -> Result<Option<Value>, String>;
    fn vault_write(&self, path: &str, value: Value) -> Result<(), String>;
    fn vault_delete(&self, path: &str) -> Result<(), String>;
    /// Run podman with `args`, feeding `stdin` when set: (exit code, stdout, stderr).
    fn podman(
        &self,
        args: &[String],
        stdin: Option<&[u8]>,
    ) -> Result<(i32, String, String), String>;
    /// One line from the terminal with echo off.
    fn read_token(&self) -> Result<String, String>;
    fn now_unix(&self) -> u64;
    fn sleep_secs(&self, s: u64);
    /// The firewall image's tag, built on first use.
    fn fw_image(&self) -> Result<String, String>;
    /// Set (`Some`) or clear (`None`) `mesh_ip` in this host's
    /// `plan/fleet/peers/<host>.yaml`, keeping every other field.
    fn record_mesh_ip(&self, ip: Option<&str>) -> Result<(), String>;
}

/// Record `ip` in the peer file, or refuse naming the file it could not write.
fn record_ip(h: &dyn MeshHost, ip: &str, out: &mut dyn Write) -> i32 {
    match h.record_mesh_ip(Some(ip)) {
        Ok(()) => 0,
        Err(e) => refuse(
            out,
            &format!("mesh-login:peer-file:{e}"),
            "the node is up but its Mesh address could not be written to plan/fleet/peers/<host>.yaml",
            "run `tillandsias --mesh-login` again from the checkout (or set TILLANDSIAS_MSG_PEERS_DIR); a joined node only records its address",
        ),
    }
}

fn args(a: &[&str]) -> Vec<String> {
    a.iter().map(|s| s.to_string()).collect()
}

/// The nftables ruleset written into the node's namespace before it starts.
/// Input from the Mesh (its range, IPv4 and IPv6 ULA) accepts replies first,
/// then new TCP to the link port, then drops; forwarding drops everything.
pub(crate) fn firewall_ruleset() -> String {
    format!(
        "table inet tillandsias_mesh {{\n\
         \tchain input {{\n\
         \t\ttype filter hook input priority 0; policy accept;\n\
         \t\tct state established,related accept\n\
         \t\tip saddr 100.96.0.0/12 tcp dport {MESH_LINK_PORT} ct state new accept\n\
         \t\tip saddr 100.96.0.0/12 drop\n\
         \t\tip6 saddr fd00::/8 tcp dport {MESH_LINK_PORT} ct state new accept\n\
         \t\tip6 saddr fd00::/8 drop\n\
         \t}}\n\
         \tchain forward {{\n\
         \t\ttype filter hook forward priority 0; policy drop;\n\
         \t}}\n\
         }}\n"
    )
}

/// `podman run` arguments for the node: its pod's namespace, the fixed profile.
pub(crate) fn node_run_args(image: &str) -> Vec<String> {
    let mut a = args(&[
        "run",
        "-d",
        "--name",
        MESH_CONTAINER,
        "--pod",
        MESH_POD,
        "--cap-drop=ALL",
        "--cap-add=NET_ADMIN",
        "--device",
        "/dev/net/tun",
        "--security-opt",
        "no-new-privileges",
        "--security-opt",
        "label=disable",
        "--memory",
        "1g",
        "--pids-limit",
        "256",
        "-e",
        "SRCNAT_ENABLED=false",
        "-v",
    ]);
    a.push(format!("{MESH_VOLUME}:/var/lib/cloudflare-warp"));
    a.push("--secret".into());
    a.push(format!("{MESH_SECRET},type=env,target=MESH_NODE_TOKEN"));
    a.push(image.into());
    a
}

/// The first Mesh IPv4 address in `ip -o -4 addr show` output.
pub(crate) fn parse_mesh_ip(ip_addr_output: &str) -> Option<String> {
    ip_addr_output.split_whitespace().find_map(|w| {
        let addr = w.split('/').next()?;
        let v: std::net::Ipv4Addr = addr.parse().ok()?;
        (u32::from(v) & MESH_V4.1 == MESH_V4.0).then(|| addr.to_string())
    })
}

/// The node's Mesh address, `None` when the node is absent or has none.
fn mesh_ip(h: &dyn MeshHost) -> Option<String> {
    let (code, out, _) = h
        .podman(
            &args(&["exec", MESH_CONTAINER, "ip", "-o", "-4", "addr", "show"]),
            None,
        )
        .ok()?;
    (code == 0).then(|| parse_mesh_ip(&out)).flatten()
}

fn node_exists(h: &dyn MeshHost) -> bool {
    matches!(
        h.podman(&args(&["container", "exists", MESH_CONTAINER]), None),
        Ok((0, _, _))
    )
}

/// A node token: one line, no whitespace inside.
fn clean_token(raw: &str) -> Option<String> {
    let t = raw.trim();
    (!t.is_empty() && !t.chars().any(char::is_whitespace)).then(|| t.to_string())
}

fn refuse(out: &mut dyn Write, token: &str, why: &str, remedy: &str) -> i32 {
    let _ = writeln!(out, "refused:{token}\n  why: {why}\n  remedy: {remedy}");
    1
}

/// `--mesh-login`. `accept_terms` is the operator's `--accept-image-terms`.
pub(crate) fn login(
    h: &dyn MeshHost,
    image: &str,
    accept_terms: bool,
    replace_token: bool,
    out: &mut dyn Write,
) -> i32 {
    if let Some(ip) = mesh_ip(h) {
        // A joined node still records its address: this repairs a peer file
        // an earlier run could not write, and prompts for nothing.
        if record_ip(h, &ip, out) != 0 {
            return 1;
        }
        let _ = writeln!(out, "skip:mesh-login:joined:{ip}");
        return 0;
    }
    let stored = match h.vault_read(MESH_NODE_PATH) {
        Ok(v) => v,
        Err(e) => {
            return refuse(
                out,
                &format!("mesh-login:vault:{e}"),
                "the node token is stored only in Vault, and Vault could not be read",
                "start Tillandsias so its Vault is up, then run `tillandsias --mesh-login` again",
            );
        }
    };
    let terms_at = stored
        .as_ref()
        .and_then(|v| v["terms_accepted_at"].as_u64())
        .or(accept_terms.then(|| h.now_unix()));
    let Some(terms_at) = terms_at else {
        return refuse(
            out,
            &format!("mesh-login:image-terms-not-accepted:{IMAGE_TERMS_URL}"),
            "the node runs Cloudflare's cloudflare/mesh image, and its terms have not been accepted on this host",
            "read the terms at the link, then run `tillandsias --mesh-login --accept-image-terms`",
        );
    };
    if image.is_empty() {
        return refuse(
            out,
            "mesh-login:image-not-pinned",
            "the cloudflare/mesh image has no recorded digest, and an unpinned image is never pulled",
            "record the accepted image digest in mesh_login::MESH_IMAGE_PIN (3009-tau8)",
        );
    }
    // A token already in Vault is reused (operator report 2026-12-21: a
    // re-run after a failed start asked for it again); --replace-token asks.
    if !replace_token
        && let Some(token) = stored
            .as_ref()
            .and_then(|v| v["token"].as_str())
            .and_then(clean_token)
    {
        let _ = writeln!(out, "skip:mesh-login:token-stored:{MESH_NODE_PATH}");
        return start_node(h, image, &token, out);
    }
    let _ = writeln!(
        out,
        "Add this host as a Mesh node, then paste its token here:\n  {ADD_NODE_URL}"
    );
    let _ = write!(out, "Mesh node token (not shown): ");
    let _ = out.flush();
    let Some(token) = h.read_token().ok().as_deref().and_then(clean_token) else {
        return refuse(
            out,
            "mesh-login:no-token",
            "no token was read, or it was not one line without spaces",
            "copy the node token from the dashboard and run `tillandsias --mesh-login` again",
        );
    };
    let record = json!({"token": token, "stored_at": h.now_unix(), "terms_accepted_at": terms_at});
    if let Err(e) = h.vault_write(MESH_NODE_PATH, record) {
        return refuse(
            out,
            &format!("mesh-login:store-failed:{e}"),
            "the token could not be stored in Vault, so nothing was started",
            "start Tillandsias so its Vault is up, then run `tillandsias --mesh-login` again",
        );
    }
    let _ = writeln!(out, "ok:mesh-login:token-stored:{MESH_NODE_PATH}");
    start_node(h, image, &token, out)
}

/// Pod, firewall, then the node with the token through a short-lived secret.
fn start_node(h: &dyn MeshHost, image: &str, token: &str, out: &mut dyn Write) -> i32 {
    let step = |a: Vec<String>, stdin: Option<&[u8]>| -> Result<(), String> {
        match h.podman(&a, stdin) {
            Ok((0, _, _)) => Ok(()),
            Ok((c, _, e)) => Err(format!(
                "{}:exit-{c}:{}",
                a[0],
                e.trim().lines().next().unwrap_or("")
            )),
            Err(e) => Err(format!("{}:{e}", a[0])),
        }
    };
    if !matches!(
        h.podman(&args(&["pod", "exists", MESH_POD]), None),
        Ok((0, _, _))
    ) && let Err(e) = step(
        args(&[
            "pod",
            "create",
            "--name",
            MESH_POD,
            "--network",
            MESH_EGRESS_NET,
        ]),
        None,
    ) {
        return refuse(
            out,
            &format!("mesh-login:pod:{e}"),
            "the node's own network namespace could not be created",
            "run `tillandsias --ensure-enclave`, then `tillandsias --mesh-login` again",
        );
    }
    let fw = match h.fw_image() {
        Ok(t) => t,
        Err(e) => {
            return refuse(
                out,
                &format!("mesh-login:firewall-image:{e}"),
                "the nftables image that writes the firewall could not be built, so the node was not started",
                "run `tillandsias --mesh-login --debug` to see the build error",
            );
        }
    };
    let rules = firewall_ruleset();
    let fw_run = args(&[
        "run",
        "--rm",
        "-i",
        "--pod",
        MESH_POD,
        "--cap-drop=ALL",
        "--cap-add=NET_ADMIN",
        fw.as_str(),
        "nft",
        "-f",
        "-",
    ]);
    if let Err(e) = step(fw_run, Some(rules.as_bytes())) {
        return refuse(
            out,
            &format!("mesh-login:firewall:{e}"),
            "the firewall could not be written before the node starts, so the node was not started",
            "run `tillandsias --mesh-login --debug`; the nft error is named above",
        );
    }
    let _ = writeln!(out, "ok:mesh-login:firewall-before-connect");
    if let Err(e) = step(
        args(&["secret", "create", MESH_SECRET, "-"]),
        Some(token.as_bytes()),
    ) {
        return refuse(
            out,
            &format!("mesh-login:secret:{e}"),
            "the token could not be handed to podman for the node's start",
            "run `tillandsias --mesh-login` again",
        );
    }
    let started = step(node_run_args(image), None);
    // The secret exists only while the container is created, on every path.
    let _ = h.podman(&args(&["secret", "rm", MESH_SECRET]), None);
    if let Err(e) = started {
        return refuse(
            out,
            &format!("mesh-login:node:{e}"),
            "the Mesh node container did not start",
            "run `tillandsias --mesh-status`, then `tillandsias --mesh-logout` and `--mesh-login` again",
        );
    }
    let mut ip = None;
    for _ in 0..30 {
        ip = mesh_ip(h);
        if ip.is_some() {
            break;
        }
        h.sleep_secs(2);
    }
    let Some(ip) = ip else {
        return refuse(
            out,
            "mesh-login:registers-no-mesh-ip",
            "the node started but has no Mesh address after 60 s",
            "run `tillandsias --mesh-status`; if it stays down, `podman logs tillandsias-warp` names why",
        );
    };
    let listed = h.podman(
        &args(&[
            "run",
            "--rm",
            "--pod",
            MESH_POD,
            "--cap-drop=ALL",
            "--cap-add=NET_ADMIN",
            fw.as_str(),
            "nft",
            "list",
            "table",
            "inet",
            "tillandsias_mesh",
        ]),
        None,
    );
    match listed {
        Ok((0, o, _)) if o.contains(&format!("dport {MESH_LINK_PORT}")) => {
            let _ = writeln!(out, "ok:mesh-login:firewall-intact-after-enrolment");
        }
        _ => {
            return refuse(
                out,
                "mesh-login:firewall-replaced",
                "the node has an address but the firewall is no longer in its namespace",
                "run `tillandsias --mesh-logout`; the node must not stay up without it",
            );
        }
    }
    if record_ip(h, &ip, out) != 0 {
        return 1;
    }
    let _ = writeln!(out, "ok:mesh-login:joined:{ip}");
    0
}

/// `--mesh-logout`: the node, its pod and volume, and the Vault entry.
pub(crate) fn logout(h: &dyn MeshHost, out: &mut dyn Write) -> i32 {
    let _ = h.podman(
        &args(&["rm", "--force", "--time", "10", MESH_CONTAINER]),
        None,
    );
    let _ = h.podman(&args(&["pod", "rm", "--force", MESH_POD]), None);
    let _ = h.podman(&args(&["volume", "rm", "--force", MESH_VOLUME]), None);
    let _ = h.podman(&args(&["secret", "rm", MESH_SECRET]), None);
    if let Err(e) = h.vault_delete(MESH_NODE_PATH) {
        return refuse(
            out,
            &format!("mesh-logout:vault:{e}"),
            "the node is removed but the token is still in Vault",
            "start Tillandsias so its Vault is up, then run `tillandsias --mesh-logout` again",
        );
    }
    if let Err(e) = h.record_mesh_ip(None) {
        return refuse(
            out,
            &format!("mesh-logout:peer-file:{e}"),
            "the node and its token are removed but mesh_ip is still in plan/fleet/peers/<host>.yaml",
            "run `tillandsias --mesh-logout` again from the checkout (or set TILLANDSIAS_MSG_PEERS_DIR)",
        );
    }
    let _ = writeln!(out, "ok:mesh-logout:removed");
    0
}

/// `--mesh-status`: one line.
pub(crate) fn status(h: &dyn MeshHost, out: &mut dyn Write) -> i32 {
    if let Some(ip) = mesh_ip(h) {
        let _ = writeln!(out, "ok:mesh:up:{ip}");
        0
    } else if node_exists(h) {
        let _ = writeln!(out, "down:mesh:no-address");
        3
    } else {
        let _ = writeln!(out, "down:mesh:not-joined");
        3
    }
}

/// The live host: the Cloudflare Vault store, podman, the terminal.
#[cfg(feature = "vault")]
struct LiveHost {
    store: crate::vault_bootstrap::VaultCloudflareTokenStore,
}

#[cfg(feature = "vault")]
impl MeshHost for LiveHost {
    fn vault_read(&self, p: &str) -> Result<Option<Value>, String> {
        self.store.read_record(p)
    }
    fn vault_write(&self, p: &str, v: Value) -> Result<(), String> {
        use crate::vault_bootstrap::CloudflareTokenStore;
        self.store.write_record(p, v)
    }
    fn vault_delete(&self, p: &str) -> Result<(), String> {
        use crate::vault_bootstrap::CloudflareTokenStore;
        self.store.delete_record(p)
    }
    fn podman(&self, a: &[String], stdin: Option<&[u8]>) -> Result<(i32, String, String), String> {
        let budget = std::time::Duration::from_secs(600);
        let mut c = tillandsias_podman::podman_cmd_sync();
        c.args(a);
        let o = match stdin {
            Some(b) => c.output_bounded_with_stdin(b, budget),
            None => c.output_bounded(budget),
        }
        .map_err(|e| e.to_string())?;
        Ok((
            o.status.code().unwrap_or(-1),
            String::from_utf8_lossy(&o.stdout).into_owned(),
            String::from_utf8_lossy(&o.stderr).into_owned(),
        ))
    }
    fn read_token(&self) -> Result<String, String> {
        crate::cloudflare_login::read_paste_line_from_terminal()
    }
    fn now_unix(&self) -> u64 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0)
    }
    fn sleep_secs(&self, s: u64) {
        std::thread::sleep(std::time::Duration::from_secs(s));
    }
    fn fw_image(&self) -> Result<String, String> {
        crate::mesh_fw_image(self.store.debug)
    }
    fn record_mesh_ip(&self, ip: Option<&str>) -> Result<(), String> {
        let dir = crate::msg_identity::peers_dir(None)?;
        let host = tillandsias_msg::store::local_host_label();
        crate::msg_identity::set_peer_field(&dir, &host, "mesh_ip", ip).map(|_| ())
    }
}

/// The binary's entry for the three flags. Returns the exit code.
#[cfg(feature = "vault")]
pub(crate) fn run_cli(user_args: &[String]) -> i32 {
    let h = LiveHost {
        store: crate::vault_bootstrap::VaultCloudflareTokenStore {
            debug: user_args.iter().any(|a| a == "--debug"),
            may_start_vault: true,
        },
    };
    let mut out = std::io::stdout();
    if user_args.iter().any(|a| a == "--mesh-logout") {
        logout(&h, &mut out)
    } else if user_args.iter().any(|a| a == "--mesh-status") {
        status(&h, &mut out)
    } else {
        let accept = user_args.iter().any(|a| a == "--accept-image-terms");
        let replace = user_args.iter().any(|a| a == "--replace-token");
        login(&h, MESH_IMAGE_PIN, accept, replace, &mut out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;
    use std::collections::BTreeMap;

    const TOKEN: &str = "eyJhIjoiZmFrZS1ub2RlLXRva2VuIn0";
    const IMAGE: &str = "docker.io/cloudflare/mesh@sha256:0000";

    /// Records every call; `joined` makes the node report a Mesh address.
    #[derive(Default)]
    struct Fake {
        vault: RefCell<BTreeMap<String, Value>>,
        calls: RefCell<Vec<(Vec<String>, Option<String>)>>,
        joined: RefCell<bool>,
        reads: RefCell<u32>,
        /// What `record_mesh_ip` last wrote; `peer_fails` makes it refuse.
        peer_ip: RefCell<Option<String>>,
        peer_fails: bool,
        wipe_firewall: bool,
        token_line: String,
    }

    impl MeshHost for Fake {
        fn vault_read(&self, p: &str) -> Result<Option<Value>, String> {
            Ok(self.vault.borrow().get(p).cloned())
        }
        fn vault_write(&self, p: &str, v: Value) -> Result<(), String> {
            self.vault.borrow_mut().insert(p.into(), v);
            Ok(())
        }
        fn vault_delete(&self, p: &str) -> Result<(), String> {
            self.vault.borrow_mut().remove(p);
            Ok(())
        }
        fn podman(
            &self,
            a: &[String],
            stdin: Option<&[u8]>,
        ) -> Result<(i32, String, String), String> {
            self.calls.borrow_mut().push((
                a.to_vec(),
                stdin.map(|s| String::from_utf8_lossy(s).into_owned()),
            ));
            let j = *self.joined.borrow();
            Ok(
                match a.iter().map(String::as_str).collect::<Vec<_>>().as_slice() {
                    ["exec", _, "ip", ..] if j => (
                        0,
                        "3: CloudflareWARP inet 100.96.0.7/32 scope global\n".into(),
                        String::new(),
                    ),
                    ["exec", ..] => (125, String::new(), "no such container".into()),
                    ["container", "exists", _] => {
                        (if j { 0 } else { 1 }, String::new(), String::new())
                    }
                    ["pod", "exists", _] => (1, String::new(), String::new()),
                    ["run", "-d", ..] => {
                        *self.joined.borrow_mut() = true;
                        (0, "id".into(), String::new())
                    }
                    [.., "nft", "list", "table", "inet", "tillandsias_mesh"]
                        if !self.wipe_firewall =>
                    {
                        (0, firewall_ruleset(), String::new())
                    }
                    [.., "nft", "list", "table", "inet", "tillandsias_mesh"] => {
                        (1, String::new(), "no such table".into())
                    }
                    _ => (0, String::new(), String::new()),
                },
            )
        }
        fn read_token(&self) -> Result<String, String> {
            *self.reads.borrow_mut() += 1;
            Ok(self.token_line.clone())
        }
        fn now_unix(&self) -> u64 {
            1_800_000_000
        }
        fn sleep_secs(&self, _: u64) {}
        fn fw_image(&self) -> Result<String, String> {
            Ok("localhost/tillandsias-mesh-fw:test".into())
        }
        fn record_mesh_ip(&self, ip: Option<&str>) -> Result<(), String> {
            if self.peer_fails {
                return Err("no-peers-dir".into());
            }
            *self.peer_ip.borrow_mut() = ip.map(str::to_string);
            Ok(())
        }
    }

    fn fake() -> Fake {
        Fake {
            token_line: format!("{TOKEN}\n"),
            ..Fake::default()
        }
    }

    fn run_login(f: &Fake, accept: bool) -> (i32, String) {
        let mut out = Vec::new();
        let rc = login(f, IMAGE, accept, false, &mut out);
        (rc, String::from_utf8(out).unwrap())
    }

    #[test]
    fn the_token_never_leaves_vault_except_into_the_starting_container() {
        let f = fake();
        let (rc, out) = run_login(&f, true);
        assert_eq!(rc, 0, "{out}");
        assert!(out.contains("ok:mesh-login:joined:100.96.0.7"), "{out}");
        assert!(!out.contains(TOKEN), "the token was printed: {out}");
        assert_eq!(f.vault.borrow()[MESH_NODE_PATH]["token"], TOKEN);
        let calls = f.calls.borrow();
        for (a, stdin) in calls.iter() {
            assert!(!a.iter().any(|x| x.contains(TOKEN)), "token in argv: {a:?}");
            let fed = stdin.as_deref().is_some_and(|s| s.contains(TOKEN));
            assert!(!fed || a[..2] == ["secret", "create"], "token fed to {a:?}");
        }
        let pos = |p: &[&str]| {
            calls
                .iter()
                .position(|(a, _)| a.len() >= p.len() && a[..p.len()] == *p)
        };
        let (create, run, rm) = (
            pos(&["secret", "create"]).expect("secret create"),
            pos(&["run", "-d"]).expect("node run"),
            pos(&["secret", "rm"]).expect("secret rm"),
        );
        assert!(create < run && run < rm, "{calls:?}");
    }

    #[test]
    fn the_node_runs_in_its_own_namespace_with_the_fixed_profile() {
        let a = node_run_args(IMAGE);
        let has = |x: &str| a.iter().any(|y| y == x);
        assert!(!a.iter().any(|x| x.starts_with("--network")), "{a:?}");
        assert!(a.windows(2).any(|w| w == ["--pod", MESH_POD]));
        for x in [
            "--cap-drop=ALL",
            "--cap-add=NET_ADMIN",
            "/dev/net/tun",
            "SRCNAT_ENABLED=false",
        ] {
            assert!(has(x), "{x} missing: {a:?}");
        }
        assert!(
            !a.iter().any(|x| x.contains("privileged")
                || x.contains("ip_forward")
                || x.contains("tillandsias-enclave")),
            "{a:?}"
        );
        assert_eq!(a.iter().filter(|x| x.starts_with("--cap-add")).count(), 1);
    }

    #[test]
    fn the_firewall_is_written_before_the_node_and_admits_only_the_link_port() {
        let f = fake();
        run_login(&f, true);
        let calls = f.calls.borrow();
        let fw = calls
            .iter()
            .position(|(a, _)| a.iter().any(|x| x == "-f"))
            .expect("nft -f");
        let run = calls
            .iter()
            .position(|(a, _)| a[..2] == ["run", "-d"])
            .unwrap();
        assert!(fw < run);
        let rules = calls[fw].1.as_deref().unwrap();
        let est = rules.find("ct state established,related accept").unwrap();
        let port = rules.find("tcp dport 48650").unwrap();
        let drop = rules.find("ip saddr 100.96.0.0/12 drop").unwrap();
        assert!(est < port && port < drop, "{rules}");
        assert!(rules.contains("hook forward priority 0; policy drop;"));
    }

    #[test]
    fn a_replaced_firewall_after_enrolment_is_refused() {
        let f = Fake {
            wipe_firewall: true,
            ..fake()
        };
        let (rc, out) = run_login(&f, true);
        assert_ne!(rc, 0);
        assert!(
            out.contains("refused:mesh-login:firewall-replaced"),
            "{out}"
        );
    }

    #[test]
    fn a_second_run_prompts_for_nothing() {
        let f = fake();
        *f.joined.borrow_mut() = true;
        let (rc, out) = run_login(&f, false);
        assert_eq!((rc, out.trim()), (0, "skip:mesh-login:joined:100.96.0.7"));
        assert_eq!(*f.reads.borrow(), 0);
    }

    /// 3009-tau8 spec: the node's Mesh address is recorded as `mesh_ip` in
    /// the peer file, on a fresh join and on a second run alike.
    #[test]
    fn a_join_records_mesh_ip_in_the_peer_file() {
        let f = fake();
        let (rc, out) = run_login(&f, true);
        assert_eq!(rc, 0, "{out}");
        assert_eq!(f.peer_ip.borrow().as_deref(), Some("100.96.0.7"));
        let g = fake();
        *g.joined.borrow_mut() = true;
        assert_eq!(run_login(&g, false).0, 0);
        assert_eq!(g.peer_ip.borrow().as_deref(), Some("100.96.0.7"));
    }

    #[test]
    fn an_unwritable_peer_file_is_refused_not_reported_joined() {
        let f = Fake {
            peer_fails: true,
            ..fake()
        };
        let (rc, out) = run_login(&f, true);
        assert_ne!(rc, 0);
        assert!(
            out.contains("refused:mesh-login:peer-file:no-peers-dir"),
            "{out}"
        );
        assert!(!out.contains("ok:mesh-login:joined"), "{out}");
    }

    /// Operator report 2026-12-21: a node that did not start, re-run, asked
    /// for the token again. A stored token is reused; --replace-token asks.
    #[test]
    fn a_stored_token_is_reused_unless_replaced() {
        let f = fake();
        f.vault.borrow_mut().insert(
            MESH_NODE_PATH.into(),
            json!({"token": TOKEN, "stored_at": 1, "terms_accepted_at": 1}),
        );
        let (rc, out) = run_login(&f, false);
        assert_eq!(rc, 0, "{out}");
        assert!(out.contains("skip:mesh-login:token-stored"), "{out}");
        assert_eq!(
            *f.reads.borrow(),
            0,
            "the stored token must not be asked for"
        );
        let g = fake();
        g.vault.borrow_mut().insert(
            MESH_NODE_PATH.into(),
            json!({"token": "old", "stored_at": 1, "terms_accepted_at": 1}),
        );
        let mut o = Vec::new();
        assert_eq!(login(&g, IMAGE, false, true, &mut o), 0);
        assert_eq!(*g.reads.borrow(), 1, "--replace-token asks once");
        assert_eq!(g.vault.borrow()[MESH_NODE_PATH]["token"], TOKEN);
    }

    #[test]
    fn unaccepted_image_terms_pull_nothing_and_refuse() {
        let f = fake();
        let (rc, out) = run_login(&f, false);
        assert_ne!(rc, 0);
        assert!(
            out.contains("refused:mesh-login:image-terms-not-accepted:"),
            "{out}"
        );
        assert_eq!(*f.reads.borrow(), 0);
        assert!(
            !f.calls
                .borrow()
                .iter()
                .any(|(a, _)| a[0] == "run" || a[0] == "pull")
        );
    }

    #[test]
    fn an_unpinned_image_is_refused_before_the_prompt() {
        let f = fake();
        let mut out = Vec::new();
        assert_ne!(login(&f, "", true, false, &mut out), 0);
        assert!(
            String::from_utf8(out)
                .unwrap()
                .contains("refused:mesh-login:image-not-pinned")
        );
        assert_eq!(*f.reads.borrow(), 0);
    }

    #[test]
    fn logout_leaves_nothing_behind() {
        let f = fake();
        run_login(&f, true);
        let mut out = Vec::new();
        assert_eq!(logout(&f, &mut out), 0);
        assert!(!f.vault.borrow().contains_key(MESH_NODE_PATH));
        assert_eq!(*f.peer_ip.borrow(), None, "mesh_ip must be cleared");
        let calls = f.calls.borrow();
        for p in [&["rm", "--force"][..], &["pod", "rm"], &["volume", "rm"]] {
            assert!(
                calls.iter().any(|(a, _)| a[..p.len()] == *p),
                "{p:?} not called"
            );
        }
    }

    #[test]
    fn mesh_addresses_are_recognised_and_others_are_not() {
        assert_eq!(
            parse_mesh_ip("inet 100.96.0.7/32"),
            Some("100.96.0.7".into())
        );
        assert_eq!(
            parse_mesh_ip("inet 100.111.255.1/32"),
            Some("100.111.255.1".into())
        );
        assert_eq!(parse_mesh_ip("inet 100.112.0.1/32 inet 10.0.0.5/24"), None);
        assert_eq!(parse_mesh_ip("inet 127.0.0.1/8"), None);
    }

    #[test]
    fn a_token_with_spaces_or_empty_is_refused() {
        assert_eq!(clean_token("  abc  \n"), Some("abc".into()));
        assert_eq!(clean_token("a b"), None);
        assert_eq!(clean_token("\n"), None);
    }

    #[test]
    fn status_names_each_state_in_one_line() {
        let run = |f: &Fake| {
            let mut out = Vec::new();
            let rc = status(f, &mut out);
            (rc, String::from_utf8(out).unwrap().trim().to_string())
        };
        let f = fake();
        assert_eq!(run(&f), (3, "down:mesh:not-joined".into()));
        *f.joined.borrow_mut() = true;
        assert_eq!(run(&f), (0, "ok:mesh:up:100.96.0.7".into()));
    }

    #[test]
    fn the_shipped_image_is_pinned_by_digest() {
        let (repo, digest) = MESH_IMAGE_PIN.split_once("@sha256:").expect("a digest pin");
        assert_eq!(repo, "docker.io/cloudflare/mesh");
        assert_eq!(digest.len(), 64);
        assert!(digest.chars().all(|c| c.is_ascii_hexdigit()));
    }
}
