//! This Windows host's identity, handed to every forge the tray launches
//! (order 2869-gbh4, the Windows half; the macOS half is #2434).
//!
//! Inside the WSL2 guest the launcher cannot see this machine: the node name is
//! the distro's, so 2863-wyby's `host_identity::decide` says `unknown` unless
//! it is given `TILLANDSIAS_HOST_ID` / `TILLANDSIAS_HOST_OS` as INPUTS. The tray
//! is the one process that knows both, so it passes them:
//!   - project and agent lanes run the guest launcher directly through
//!     `wsl.exe -d <distro> -- <argv>`; the argv gains a `/usr/bin/env K=V ...`
//!     prefix (every token stays wt-safe: [a-z0-9_-] names, `=`, `/`);
//!   - the guest's `tillandsias-headless.service` (the vsock daemon, which
//!     launches lanes opened over the control wire) carries them as
//!     `Environment=` lines.
//!
//! Never guess: the name is the operator's own `TILLANDSIAS_HOST_ID` when set,
//! else `COMPUTERNAME`, in the fleet's short form (domain stripped, lowercased,
//! [a-z0-9_-] only). A name that fails that shape is left out, so the guest
//! says `unknown` rather than a wrong name. `TILLANDSIAS_HOST_SOURCE` is the
//! launcher's OUTPUT and is never set here.
//!
//! @trace order:2869-gbh4, order:2863-wyby

pub(crate) const HOST_ID_ENV: &str = "TILLANDSIAS_HOST_ID";
pub(crate) const HOST_OS_ENV: &str = "TILLANDSIAS_HOST_OS";
/// The curated-metrics opt-in, read by the guest's forge launcher.
const CURATED_METRICS_ENV: &str = "TILLANDSIAS_CURATED_METRICS";
const HOST_OS: &str = "windows";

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

/// The operator's `TILLANDSIAS_HOST_ID` first, else `COMPUTERNAME`.
fn resolve_name(
    input: Option<String>,
    computer_name: impl FnOnce() -> Option<String>,
) -> Option<String> {
    if let Some(n) = input.as_deref().and_then(short_name) {
        return Some(n);
    }
    computer_name().as_deref().and_then(short_name)
}

fn pairs_from(name: Option<String>) -> Vec<(String, String)> {
    let mut v = Vec::with_capacity(2);
    if let Some(n) = name {
        v.push((HOST_ID_ENV.to_string(), n));
    }
    v.push((HOST_OS_ENV.to_string(), HOST_OS.to_string()));
    v
}

/// The env pairs every guest lane launch carries: the OS always, the name when
/// one resolved.
pub(crate) fn env_pairs() -> Vec<(String, String)> {
    let mut pairs = pairs_from(resolve_name(std::env::var(HOST_ID_ENV).ok(), || {
        std::env::var("COMPUTERNAME").ok()
    }));
    pairs.extend(curated_metrics_pair(
        std::env::var(CURATED_METRICS_ENV).ok().as_deref(),
    ));
    pairs
}

/// Curated metrics in a Windows guest (2703-fjbp's opt-in): the pair a lane
/// launch carries only when the tray's own environment says exactly 1.
fn curated_metrics_pair(value: Option<&str>) -> Option<(String, String)> {
    (value == Some("1")).then(|| (CURATED_METRICS_ENV.to_string(), "1".to_string()))
}

/// `in_vm_argv` run under `/usr/bin/env K=V ...`, so the guest launcher that
/// `wsl.exe` starts reads the pairs as its own environment.
pub(crate) fn with_env_prefix(pairs: &[(String, String)], in_vm_argv: Vec<String>) -> Vec<String> {
    let mut v = Vec::with_capacity(in_vm_argv.len() + pairs.len() + 1);
    v.push("/usr/bin/env".to_string());
    v.extend(pairs.iter().map(|(k, val)| format!("{k}={val}")));
    v.extend(in_vm_argv);
    v
}

/// The pairs as systemd `Environment=` lines for the guest's headless unit.
/// Safe unquoted: names passed `short_name` and the OS is a constant.
pub(crate) fn unit_env_lines(pairs: &[(String, String)]) -> String {
    pairs
        .iter()
        .map(|(k, v)| format!("Environment={k}={v}\n"))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_short_form_matches_the_fleet_chain() {
        assert_eq!(short_name("YOLANDA").as_deref(), Some("yolanda"));
        assert_eq!(short_name("Esme.corp.lan").as_deref(), Some("esme"));
        assert_eq!(short_name("  yoga \r\n").as_deref(), Some("yoga"));
        assert_eq!(short_name(""), None);
        assert_eq!(short_name("bad name"), None);
        assert_eq!(short_name("x;rm -rf /"), None);
    }

    #[test]
    fn the_operator_input_wins_then_computername() {
        let never = || -> Option<String> { panic!("must not be consulted") };
        assert_eq!(
            resolve_name(Some("Studio.lan".into()), never).as_deref(),
            Some("studio")
        );
        assert_eq!(
            resolve_name(None, || Some("YOLANDA".into())).as_deref(),
            Some("yolanda")
        );
        assert_eq!(
            resolve_name(Some("  ".into()), || Some("ESME".into())).as_deref(),
            Some("esme")
        );
    }

    #[test]
    fn the_curated_metrics_opt_in_is_carried_only_when_it_is_exactly_1() {
        for off in [None, Some(""), Some("0"), Some("yes"), Some("1; reboot")] {
            assert_eq!(curated_metrics_pair(off), None, "{off:?}");
        }
        let pair = curated_metrics_pair(Some("1")).expect("opted in");
        assert_eq!(
            unit_env_lines(std::slice::from_ref(&pair)),
            "Environment=TILLANDSIAS_CURATED_METRICS=1\n"
        );
        assert_eq!(
            with_env_prefix(&[pair], vec!["tillandsias-headless".into()]),
            [
                "/usr/bin/env",
                "TILLANDSIAS_CURATED_METRICS=1",
                "tillandsias-headless"
            ]
        );
    }

    #[test]
    fn no_usable_name_is_left_out_and_never_guessed() {
        let pairs = pairs_from(resolve_name(None, || Some("??".into())));
        assert_eq!(
            pairs,
            vec![(HOST_OS_ENV.to_string(), "windows".to_string())]
        );
        assert!(!unit_env_lines(&pairs).contains("TILLANDSIAS_HOST_SOURCE"));
    }

    #[test]
    fn the_prefix_runs_the_lane_under_env_and_stays_wt_safe() {
        let pairs = pairs_from(Some("yolanda".into()));
        let argv = with_env_prefix(
            &pairs,
            vec![
                "/usr/local/bin/tillandsias-headless".into(),
                "--cloud".into(),
                "p".into(),
                "--claude".into(),
            ],
        );
        assert_eq!(
            argv,
            vec![
                "/usr/bin/env",
                "TILLANDSIAS_HOST_ID=yolanda",
                "TILLANDSIAS_HOST_OS=windows",
                "/usr/local/bin/tillandsias-headless",
                "--cloud",
                "p",
                "--claude"
            ]
        );
        // The same token alphabet notify_icon's wt-safety test admits.
        assert!(argv.iter().all(|a| !a.is_empty()
            && a.chars().all(|c| c.is_ascii_alphanumeric()
                || matches!(c, '/' | '\\' | '.' | '-' | '_' | ':' | '='))));
        assert_eq!(
            unit_env_lines(&pairs),
            "Environment=TILLANDSIAS_HOST_ID=yolanda\nEnvironment=TILLANDSIAS_HOST_OS=windows\n"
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
}
