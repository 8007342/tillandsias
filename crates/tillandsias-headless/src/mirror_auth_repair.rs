//! ORDER 2568-ut8k. Repair a git mirror whose Vault Agent is unauthenticated.
//!
//! WHAT WAS WRONG. On calmecacpilli (2026-12-01) `tillandsias-git-escriba`
//! published `upstream-auth:agent-unauthenticated` for three days while
//! `tillandsias --ensure-enclave` printed `ok:enclave-ensured` and touched
//! nothing. Since 2568-k3yk the mirror's Agent stops after a few failed
//! AppRole logins (`refused:relogin-capped`) and leaves the repair to the
//! host. This module is that repair's decision and outcome logic.
//!
//! THE REPAIR IS THE TRAY'S, FROM MATERIAL IT ALREADY HOLDS. It (1) clears
//! Vault's AppRole user lockout with the tray's own root credential, then
//! (2) recreates the mirror container (the repo volume is kept) through the
//! launch path, which mints fresh AppRole SecretID material. It never reads or
//! writes the GitHub token in Vault and never runs GitHub Login: the mirror's OWN
//! Vault client token is what is dead, not the GitHub credential (828-k3mq).
//!
//! A TRANSIENT OUTAGE NEVER BECOMES A PERMANENT STOP. No outcome is
//! recorded anywhere: every `--ensure-enclave` reads the verdict afresh, so a
//! deferred repair is retried on the next run. Failures are classified:
//! an outage (Vault down, sealed, a network error, a busy keyring) and an
//! unrecognised failure DEFER; an auth refusal from Vault or a tray holding no
//! Vault credential REFUSE with why/remedy, because only the operator can fix
//! those. Every detail that reaches output passes through [`redact_secrets`].
//!
//! @trace order:2568-ut8k, spec:git-mirror-service, spec:tillandsias-vault

/// The verdict namespace the mirror's probe publishes
/// (`images/git/probe-upstream-auth.sh`).
pub(crate) const UPSTREAM_AUTH_REF_PREFIX: &str = "refs/tillandsias/upstream-auth/";

/// The verdict that means the mirror's own Vault Agent cannot log in.
pub(crate) const AGENT_UNAUTHENTICATED: &str = "agent-unauthenticated";

/// The STATE of the newest verdict ref, by epoch (the last segment). The probe
/// writes the new ref before pruning the old, so several may exist; the
/// largest epoch wins. Lines that are not verdict refs are ignored.
pub(crate) fn newest_upstream_auth_state(refs: &str) -> Option<&str> {
    refs.lines()
        .filter_map(|line| {
            let rest = line.trim().strip_prefix(UPSTREAM_AUTH_REF_PREFIX)?;
            let state = rest.split('/').next()?;
            let epoch: u64 = rest.rsplit('/').next()?.parse().ok()?;
            (!state.is_empty() && rest.contains('/')).then_some((epoch, state))
        })
        .max_by_key(|(epoch, _)| *epoch)
        .map(|(_, state)| state)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RepairStep {
    /// Clear Vault's user lockout on the mirror's AppRole, so the new
    /// SecretID is not refused for the rest of the lockout window.
    ClearLockout,
    /// Remove the container (volume kept) and recreate it with fresh material.
    RecreateMirror,
}

/// The steps for a mirror whose verdict refs read `refs`. Only
/// `agent-unauthenticated` is repaired here; every other verdict (including
/// none) is left alone — `no-credential` and `denied` are GitHub-side and
/// belong to GitHub Login, which this repair must never start.
pub(crate) fn repair_plan(refs: &str) -> Vec<RepairStep> {
    match newest_upstream_auth_state(refs) {
        Some(AGENT_UNAUTHENTICATED) => vec![RepairStep::ClearLockout, RepairStep::RecreateMirror],
        _ => Vec::new(),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum FailureClass {
    /// Vault or podman unreachable, sealed, timing out; retry later.
    Outage,
    /// Live lanes depend on the mirror; recreating it would cut their clones.
    LanesLive,
    /// Vault answered and refused the tray's credential.
    AuthRefused,
    /// The tray holds no Vault credential that can re-issue the SecretID.
    NoCredential,
    /// Anything not recognised: logged redacted and retried, never a stop.
    Unrecognised,
}

impl FailureClass {
    pub(crate) fn token(self) -> &'static str {
        match self {
            Self::Outage => "outage",
            Self::LanesLive => "lanes-live",
            Self::AuthRefused => "auth-refused",
            Self::NoCredential => "no-credential",
            Self::Unrecognised => "unrecognised",
        }
    }

    /// Only the operator can fix these; everything else retries.
    pub(crate) fn needs_operator(self) -> bool {
        matches!(self, Self::AuthRefused | Self::NoCredential)
    }
}

/// Classify a failure message from the Vault client, the root-token read, or
/// podman. Auth refusals and outages are told apart; an unknown message is
/// `Unrecognised`, which retries.
pub(crate) fn classify_failure(message: &str) -> FailureClass {
    let m = message.to_ascii_lowercase();
    let has = |needles: &[&str]| needles.iter().any(|n| m.contains(n));
    // A keyring that did not answer is busy, not empty: check it first.
    if has(&["keyring locked", "did not answer", "timed out", "timeout"]) {
        return FailureClass::Outage;
    }
    if has(&[
        "no root token",
        "no first-boot handover",
        "vault feature not compiled",
        "built without the vault feature",
    ]) {
        return FailureClass::NoCredential;
    }
    if has(&[
        "vault unauthorized",
        "permission denied",
        "http 401",
        "http 403",
    ]) {
        return FailureClass::AuthRefused;
    }
    if has(&[
        "vault network error",
        "vault sealed",
        "not running",
        "connection refused",
        "http 5",
        "temporarily unavailable",
        "no route to host",
        "dns error",
    ]) {
        return FailureClass::Outage;
    }
    FailureClass::Unrecognised
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct StepError {
    pub class: FailureClass,
    pub detail: String,
}

impl StepError {
    pub(crate) fn from_message(message: impl Into<String>) -> Self {
        let detail = message.into();
        Self {
            class: classify_failure(&detail),
            detail,
        }
    }
}

/// What the repair touches. The real implementation lives in `main.rs`; the
/// tests drive a fake so the ordering and classification are pinned without
/// Vault or podman.
pub(crate) trait RepairOps {
    /// Names of live lanes that use the mirror stack; empty means none.
    fn live_lanes(&mut self) -> Result<Vec<String>, StepError>;
    fn clear_lockout(&mut self) -> Result<(), StepError>;
    fn recreate_mirror(&mut self, project: &str) -> Result<(), StepError>;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Outcome {
    /// The verdict needs no repair.
    Healthy,
    /// Lockout cleared and the mirror recreated with fresh material.
    Repaired,
    /// Not repaired this run; retried on the next one.
    Deferred(String),
    /// Not repaired; needs the operator. Also re-evaluated on the next run.
    Refused(String),
}

impl Outcome {
    pub(crate) fn line(&self, project: &str) -> String {
        match self {
            Self::Healthy => format!("ok:mirror-auth:{project}:healthy"),
            Self::Repaired => format!("ok:mirror-auth-repaired:{project}"),
            Self::Deferred(l) | Self::Refused(l) => l.clone(),
        }
    }

    pub(crate) fn is_unrepaired(&self) -> bool {
        matches!(self, Self::Deferred(_) | Self::Refused(_))
    }
}

/// Run the repair for one mirror. `refs` is its verdict-ref listing.
pub(crate) fn repair_mirror(project: &str, refs: &str, ops: &mut dyn RepairOps) -> Outcome {
    let steps = repair_plan(refs);
    if steps.is_empty() {
        return Outcome::Healthy;
    }
    match ops.live_lanes() {
        Ok(lanes) if !lanes.is_empty() => {
            let names = redact_secrets(&lanes.join(","));
            return failure_outcome(
                project,
                &StepError {
                    class: FailureClass::LanesLive,
                    detail: format!("live lanes: {names}"),
                },
            );
        }
        Ok(_) => {}
        Err(e) => return failure_outcome(project, &e),
    }
    for step in steps {
        let result = match step {
            RepairStep::ClearLockout => ops.clear_lockout(),
            RepairStep::RecreateMirror => ops.recreate_mirror(project),
        };
        if let Err(e) = result {
            return failure_outcome(project, &e);
        }
    }
    Outcome::Repaired
}

fn failure_outcome(project: &str, e: &StepError) -> Outcome {
    let class = e.class;
    let detail = redact_secrets(&e.detail);
    let (why, remedy) = match class {
        FailureClass::Outage => (
            "the mirror's Vault Agent is unauthenticated and the repair hit an outage \
             (Vault or podman did not answer)",
            "nothing to do by hand: the next `tillandsias --ensure-enclave` retries the repair; \
             if it repeats, check `podman ps` for tillandsias-vault",
        ),
        FailureClass::LanesLive => (
            "the mirror's Vault Agent is unauthenticated, but live lanes use the mirror and \
             recreating it would cut their clones (order 443)",
            "finish or stop the lanes; the next `tillandsias --ensure-enclave` repairs the mirror",
        ),
        FailureClass::Unrecognised => (
            "the mirror's Vault Agent is unauthenticated and the repair failed in a way not \
             recognised (logged redacted above)",
            "the next `tillandsias --ensure-enclave` retries; if it repeats, report this line",
        ),
        FailureClass::AuthRefused => (
            "the mirror's Vault Agent is unauthenticated and Vault refused the tray's own \
             credential, so the tray cannot re-issue the mirror's AppRole SecretID",
            "operator: check that tillandsias-vault is the instance this tray initialised \
             (`tillandsias --init`), then re-run `tillandsias --ensure-enclave`; do NOT run \
             GitHub Login, the GitHub credential is not what failed",
        ),
        FailureClass::NoCredential => (
            "the mirror's Vault Agent is unauthenticated and the tray holds no Vault root \
             credential to re-issue its AppRole SecretID",
            "operator: unlock the login keyring (it holds the Vault root token) or restore the \
             tray's Vault pairing with `tillandsias --init`, then re-run \
             `tillandsias --ensure-enclave`; do NOT run GitHub Login",
        ),
    };
    let verb = if class.needs_operator() {
        "refused"
    } else {
        "deferred"
    };
    let line = format!(
        "{verb}:mirror-auth-repair:{project}:{}\n  why: {why} ({detail}).\n  remedy: {remedy}.",
        class.token()
    );
    if class.needs_operator() {
        Outcome::Refused(line)
    } else {
        Outcome::Deferred(line)
    }
}

/// Mask anything shaped like a credential: Vault tokens (`hvs.`, `hvb.`,
/// `hvr.`, legacy `s.`), GitHub tokens, and UUIDs (an AppRole SecretID and
/// role_id are UUIDs). Applied to every detail before it is printed.
pub(crate) fn redact_secrets(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut word = String::new();
    let flush = |word: &mut String, out: &mut String| {
        if looks_secret(word) {
            out.push_str("<redacted>");
        } else {
            out.push_str(word);
        }
        word.clear();
    };
    for c in text.chars() {
        if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') {
            word.push(c);
        } else {
            flush(&mut word, &mut out);
            out.push(c);
        }
    }
    flush(&mut word, &mut out);
    out
}

fn looks_secret(word: &str) -> bool {
    let w = word.trim_end_matches('.');
    for p in ["hvs.", "hvb.", "hvr.", "s."] {
        if let Some(rest) = w.strip_prefix(p)
            && rest.len() >= 20
        {
            return true;
        }
    }
    for p in ["ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_"] {
        if w.starts_with(p) && w.len() >= p.len() + 20 {
            return true;
        }
    }
    contains_uuid(w)
}

fn contains_uuid(w: &str) -> bool {
    let b = w.as_bytes();
    if b.len() < 36 {
        return false;
    }
    (0..=b.len() - 36).any(|i| {
        b[i..i + 36].iter().enumerate().all(|(j, c)| match j {
            8 | 13 | 18 | 23 => *c == b'-',
            _ => c.is_ascii_hexdigit(),
        })
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    // Fake material only. Never real.
    const FAKE_SECRET_ID: &str = "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0";
    const FAKE_TOKEN: &str = "hvs.FAKEfakeFAKEfakeFAKEfake01";

    const UNAUTH_REFS: &str = "refs/tillandsias/upstream-auth/agent-unauthenticated/1764600000\n";

    #[derive(Default)]
    struct Fake {
        calls: Vec<&'static str>,
        lanes: Vec<String>,
        lanes_err: Option<StepError>,
        clear_err: Vec<StepError>,
        recreate_err: Option<StepError>,
    }

    impl RepairOps for Fake {
        fn live_lanes(&mut self) -> Result<Vec<String>, StepError> {
            self.calls.push("lanes");
            match self.lanes_err.take() {
                Some(e) => Err(e),
                None => Ok(self.lanes.clone()),
            }
        }
        fn clear_lockout(&mut self) -> Result<(), StepError> {
            self.calls.push("clear");
            if self.clear_err.is_empty() {
                Ok(())
            } else {
                Err(self.clear_err.remove(0))
            }
        }
        fn recreate_mirror(&mut self, _project: &str) -> Result<(), StepError> {
            self.calls.push("recreate");
            match self.recreate_err.take() {
                Some(e) => Err(e),
                None => Ok(()),
            }
        }
    }

    #[test]
    fn ensure_enclave_repairs_unauthenticated_mirror_newest_verdict_wins() {
        let refs = "refs/tillandsias/upstream-auth/authorized/100\n\
                    refs/tillandsias/upstream-auth/agent-unauthenticated/200\n";
        assert_eq!(
            newest_upstream_auth_state(refs),
            Some(AGENT_UNAUTHENTICATED)
        );
        let older = "refs/tillandsias/upstream-auth/agent-unauthenticated/100\n\
                     refs/tillandsias/upstream-auth/denied/permission/200\n";
        assert_eq!(newest_upstream_auth_state(older), Some("denied"));
        assert_eq!(newest_upstream_auth_state(""), None);
        assert_eq!(newest_upstream_auth_state("refs/heads/main\n"), None);
    }

    #[test]
    fn ensure_enclave_repairs_unauthenticated_mirror_plan_and_control() {
        assert_eq!(
            repair_plan(UNAUTH_REFS),
            vec![RepairStep::ClearLockout, RepairStep::RecreateMirror]
        );
        // Controls: no verdict, authorized, and the GitHub-side verdicts are
        // never repaired here (they belong to GitHub Login).
        for refs in [
            "",
            "refs/tillandsias/upstream-auth/authorized/1\n",
            "refs/tillandsias/upstream-auth/no-credential/1\n",
            "refs/tillandsias/upstream-auth/denied/permission/1\n",
        ] {
            assert!(repair_plan(refs).is_empty(), "{refs}");
        }
    }

    // Arm (a): a capped mirror recovers with no human step, lockout first.
    #[test]
    fn ensure_enclave_repairs_unauthenticated_mirror_clears_lockout_then_recreates() {
        let mut fake = Fake::default();
        let outcome = repair_mirror("escriba", UNAUTH_REFS, &mut fake);
        assert_eq!(outcome, Outcome::Repaired);
        assert_eq!(fake.calls, vec!["lanes", "clear", "recreate"]);
        assert_eq!(outcome.line("escriba"), "ok:mirror-auth-repaired:escriba");

        let mut control = Fake::default();
        assert_eq!(
            repair_mirror(
                "escriba",
                "refs/tillandsias/upstream-auth/authorized/1\n",
                &mut control
            ),
            Outcome::Healthy
        );
        assert!(
            control.calls.is_empty(),
            "a healthy mirror is never touched"
        );
    }

    // Arm (c): an outage defers and the next run repairs; nothing is stopped.
    #[test]
    fn ensure_enclave_repairs_unauthenticated_mirror_outage_retries() {
        let mut fake = Fake {
            clear_err: vec![StepError::from_message(
                "vault network error: error sending request: connection refused",
            )],
            ..Fake::default()
        };
        let first = repair_mirror("escriba", UNAUTH_REFS, &mut fake);
        assert!(
            matches!(&first, Outcome::Deferred(l) if l.starts_with("deferred:mirror-auth-repair:escriba:outage")),
            "{first:?}"
        );
        assert!(first.is_unrepaired());
        assert_eq!(
            fake.calls,
            vec!["lanes", "clear"],
            "no recreate into a lockout"
        );
        // Second run, Vault back: repaired.
        let second = repair_mirror("escriba", UNAUTH_REFS, &mut fake);
        assert_eq!(second, Outcome::Repaired);
    }

    #[test]
    fn ensure_enclave_repairs_unauthenticated_mirror_lanes_live_defers() {
        let mut fake = Fake {
            lanes: vec!["tillandsias-escriba-forge".into()],
            ..Fake::default()
        };
        let out = repair_mirror("escriba", UNAUTH_REFS, &mut fake);
        assert!(
            matches!(&out, Outcome::Deferred(l) if l.contains(":lanes-live")),
            "{out:?}"
        );
        assert_eq!(fake.calls, vec!["lanes"]);
    }

    // Arm (d): no tray-held credential refuses with why/remedy for the operator.
    #[test]
    fn ensure_enclave_repairs_unauthenticated_mirror_no_credential_refuses() {
        let mut fake = Fake {
            clear_err: vec![StepError::from_message(
                "vault is initialized but no first-boot handover is present and the host \
                 keychain has no root token",
            )],
            ..Fake::default()
        };
        let out = repair_mirror("escriba", UNAUTH_REFS, &mut fake);
        let Outcome::Refused(line) = &out else {
            panic!("{out:?}")
        };
        assert!(line.starts_with("refused:mirror-auth-repair:escriba:no-credential"));
        assert!(
            line.contains("\n  why: ") && line.contains("\n  remedy: "),
            "{line}"
        );
        assert!(line.contains("do NOT run GitHub Login"), "{line}");
    }

    #[test]
    fn ensure_enclave_repairs_unauthenticated_mirror_classifies_auth_vs_outage() {
        use FailureClass::*;
        assert_eq!(
            classify_failure("vault unauthorized: permission denied"),
            AuthRefused
        );
        assert_eq!(
            classify_failure("vault returned HTTP 403 Forbidden"),
            AuthRefused
        );
        assert_eq!(classify_failure("vault network error: dns error"), Outage);
        assert_eq!(classify_failure("vault sealed: Vault is sealed"), Outage);
        assert_eq!(classify_failure("Vault container is not running"), Outage);
        assert_eq!(
            classify_failure("vault returned HTTP 502 Bad Gateway: x"),
            Outage
        );
        assert_eq!(
            classify_failure("keyring locked: the OS keyring did not answer"),
            Outage
        );
        assert_eq!(
            classify_failure("host keychain has no root token"),
            NoCredential
        );
        assert_eq!(classify_failure("something new"), Unrecognised);
        // An unrecognised failure retries, never refuses.
        assert!(!Unrecognised.needs_operator());
        assert!(!Outage.needs_operator());
        assert!(AuthRefused.needs_operator());
    }

    // Arm (b): no secret reaches an outcome line. Negative controls: the raw
    // detail DOES carry the fakes (so the scan can see them), and text with
    // no secret is unchanged.
    #[test]
    fn ensure_enclave_repairs_unauthenticated_mirror_redacts_secrets() {
        let raw = format!(
            "vault returned HTTP 500: secret_id={FAKE_SECRET_ID} token \"{FAKE_TOKEN}\" ghp_FAKEfakeFAKEfakeFAKEfake01"
        );
        assert!(raw.contains(FAKE_SECRET_ID) && raw.contains(FAKE_TOKEN));
        let mut fake = Fake {
            recreate_err: Some(StepError::from_message(raw.clone())),
            ..Fake::default()
        };
        let out = repair_mirror("escriba", UNAUTH_REFS, &mut fake).line("escriba");
        assert!(!out.contains(FAKE_SECRET_ID), "{out}");
        assert!(!out.contains(FAKE_TOKEN), "{out}");
        assert!(!out.contains("ghp_FAKE"), "{out}");
        assert!(out.contains("<redacted>"), "{out}");
        assert!(
            out.starts_with("deferred:mirror-auth-repair:escriba:outage"),
            "{out}"
        );

        let plain = "vault network error: connection refused to vault:8200 (git-mirror-agent)";
        assert_eq!(redact_secrets(plain), plain);
        // Short dotted words are not tokens.
        assert_eq!(redact_secrets("s.short hvs.x"), "s.short hvs.x");
    }

    // Source pin: the repair never touches the GitHub credential or Login.
    #[test]
    fn ensure_enclave_repairs_unauthenticated_mirror_never_touches_github_credential() {
        let src = include_str!("mirror_auth_repair.rs");
        let code = src.split("#[cfg(test)]").next().expect("code half");
        for forbidden in [
            "secret/github",
            "github_login",
            "GitHubTokenStore",
            "read_bundle",
        ] {
            assert!(!code.contains(forbidden), "repair code names {forbidden}");
        }
        let main = include_str!("main.rs");
        let start = main
            .find("struct MirrorAuthRepairOps")
            .expect("real ops present in main.rs");
        let window = &main[start..start + 6000.min(main.len() - start)];
        for forbidden in [
            "secret/github",
            "github_login",
            "GitHubTokenStore",
            "read_bundle",
        ] {
            assert!(!window.contains(forbidden), "real ops name {forbidden}");
        }
    }

    // RED FIRST arm: --ensure-enclave must not print ok:enclave-ensured over
    // an unrepaired mirror. Before this order the ok line had no mirror check
    // ahead of it at all.
    #[test]
    fn ensure_enclave_repairs_unauthenticated_mirror_gates_the_ok_line() {
        let main = include_str!("main.rs");
        let start = main
            .find("fn run_ensure_enclave(")
            .expect("run_ensure_enclave");
        let body = &main[start..];
        let body = &body[..body.find("\n}\n").expect("fn end")];
        let gate = body
            .find("ensure_mirrors_authenticated(debug)?;")
            .expect("mirror gate present and propagating with ?");
        let ok = body.find("ok:enclave-ensured").expect("ok line present");
        assert!(gate < ok, "the mirror gate must run before the ok line");
        let sweep = main
            .find("fn ensure_mirrors_authenticated(")
            .expect("sweep present");
        let sweep = &main[sweep..sweep + 4000];
        assert!(
            sweep.contains("Err(unrepaired.join("),
            "unrepaired mirrors must fail the run"
        );
    }
}
