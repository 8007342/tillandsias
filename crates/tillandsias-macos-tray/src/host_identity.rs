//! The Mac's identity, handed to every forge the tray launches (order 2869-gbh4).
//!
//! Inside the guest the launcher cannot see this Mac: the VM's node name is the
//! guest's, and its kernel looks like any other Linux. 2863-wyby's
//! `host_identity::decide` therefore takes `TILLANDSIAS_HOST_ID` and
//! `TILLANDSIAS_HOST_OS` as INPUTS when the launcher has them, and says
//! `unknown` otherwise. The tray is the one process that knows both, so it
//! passes them on every guest lane launch: the PTY lanes through the launch
//! env (the guest's PTY handler starts the child with exactly that env), and
//! the `--opencode` CLI lane as exports on its guest shell command.
//!
//! Never guess: the name is the operator's own `TILLANDSIAS_HOST_ID` when set,
//! else this Mac's `LocalHostName`, in the fleet's short form (domain
//! stripped, lowercased, [a-z0-9_-] only). A name that fails that shape is
//! left out, so the guest says `unknown` rather than a wrong name.
//!
//! @trace order:2869-gbh4, order:2863-wyby

pub(crate) const HOST_ID_ENV: &str = "TILLANDSIAS_HOST_ID";
pub(crate) const HOST_OS_ENV: &str = "TILLANDSIAS_HOST_OS";
const HOST_OS: &str = "macos";

/// The fleet's short host name (808-43mw): domain stripped, lowercased, and
/// only `[a-z0-9_-]`. `None` when nothing usable is left.
pub(crate) fn short_name(raw: &str) -> Option<String> {
    let short = raw
        .trim()
        .split('.')
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    (!short.is_empty()
        && short
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'))
    .then_some(short)
}

/// The name from the operator's `TILLANDSIAS_HOST_ID` first, else the Mac's
/// `LocalHostName` (what `scutil --get LocalHostName` prints; it never carries
/// a domain), else the kernel host name.
fn resolve_name(
    input: Option<String>,
    local_host_name: impl FnOnce() -> Option<String>,
    kernel: impl FnOnce() -> Option<String>,
) -> Option<String> {
    if let Some(n) = input.as_deref().and_then(short_name) {
        return Some(n);
    }
    local_host_name()
        .as_deref()
        .and_then(short_name)
        .or_else(|| kernel().as_deref().and_then(short_name))
}

fn scutil_local_host_name() -> Option<String> {
    let out = std::process::Command::new("/usr/sbin/scutil")
        .args(["--get", "LocalHostName"])
        .output()
        .ok()?;
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).into_owned())
}

fn kernel_host_name() -> Option<String> {
    let mut buf = [0u8; 256];
    // SAFETY: gethostname writes at most buf.len() bytes into a buffer we own.
    let rc = unsafe { libc::gethostname(buf.as_mut_ptr().cast(), buf.len()) };
    if rc != 0 {
        return None;
    }
    let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    Some(String::from_utf8_lossy(&buf[..end]).into_owned())
}

/// The env pairs every guest lane launch carries: the OS always, the name when
/// one resolved.
pub(crate) fn env_pairs() -> Vec<(String, String)> {
    pairs_from(resolve_name(
        std::env::var(HOST_ID_ENV).ok(),
        scutil_local_host_name,
        kernel_host_name,
    ))
}

fn pairs_from(name: Option<String>) -> Vec<(String, String)> {
    let mut v = Vec::with_capacity(2);
    if let Some(n) = name {
        v.push((HOST_ID_ENV.to_string(), n));
    }
    v.push((HOST_OS_ENV.to_string(), HOST_OS.to_string()));
    v
}

/// The same pairs as `export K=V; ` for a guest shell command. Safe to splice
/// unquoted: names passed `short_name` and the OS is a constant.
pub(crate) fn shell_exports(pairs: &[(String, String)]) -> String {
    pairs
        .iter()
        .map(|(k, v)| format!("export {k}={v}; "))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_short_form_matches_the_fleet_chain() {
        assert_eq!(
            short_name("Tlatoanis-MacBook-Air.local").as_deref(),
            Some("tlatoanis-macbook-air")
        );
        assert_eq!(short_name("  memo \n").as_deref(), Some("memo"));
        assert_eq!(short_name(""), None);
        assert_eq!(short_name("bad name"), None);
        assert_eq!(short_name("x;rm -rf /"), None);
    }

    #[test]
    fn the_operator_input_wins_then_local_host_name_then_the_kernel() {
        let never = || -> Option<String> { panic!("must not be consulted") };
        assert_eq!(
            resolve_name(Some("Studio.lan".into()), never, never).as_deref(),
            Some("studio")
        );
        assert_eq!(
            resolve_name(None, || Some("Tlatoanis-MacBook-Air\n".into()), never).as_deref(),
            Some("tlatoanis-macbook-air")
        );
        assert_eq!(
            resolve_name(Some("  ".into()), || None, || Some("mbp.local".into())).as_deref(),
            Some("mbp")
        );
    }

    #[test]
    fn no_usable_name_is_left_out_and_never_guessed() {
        let pairs = pairs_from(resolve_name(None, || Some("??".into()), || None));
        assert_eq!(pairs, vec![(HOST_OS_ENV.to_string(), "macos".to_string())]);
    }

    #[test]
    fn the_pairs_name_the_os_and_export_cleanly() {
        let pairs = pairs_from(Some("tlatoanis-macbook-air".into()));
        assert_eq!(
            shell_exports(&pairs),
            "export TILLANDSIAS_HOST_ID=tlatoanis-macbook-air; export TILLANDSIAS_HOST_OS=macos; "
        );
    }

    /// The guest launcher reads its name input from `accel_probe::HOST_ID_ENV`
    /// (2863-wyby `Evidence::gather`). A tray sending another name would leave
    /// every forge on `unknown`; this crosses the two crates.
    #[test]
    fn the_name_input_is_the_one_the_guest_launcher_reads() {
        let guest = include_str!("../../tillandsias-headless/src/accel_probe.rs");
        let want = format!("pub const HOST_ID_ENV: &str = \"{HOST_ID_ENV}\";");
        // source-pin-ok: the env NAME is the tray->guest interface; no shared crate carries it
        assert!(
            guest.contains(&want),
            "the guest no longer reads {HOST_ID_ENV}"
        );
    }

    #[test]
    fn this_mac_resolves_a_name() {
        let pairs = env_pairs();
        assert!(
            pairs.iter().any(|(k, _)| k == HOST_ID_ENV),
            "no host name resolved on this Mac: {pairs:?}"
        );
    }
}
