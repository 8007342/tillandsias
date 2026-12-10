//! Order 2568-yu6q: rotate a RUNNING git mirror's AppRole material before its
//! SecretID dies.
//!
//! WHY. The mirror's Vault Agent logs in with a reusable SecretID whose
//! server-side TTL is 48h (`APPROLE_AGENT_SECRET_ID_TTL`), and renews a client
//! token whose hard ceiling is 24h (`APPROLE_TOKEN_MAX_TTL_SECS`). A mirror
//! started at T can therefore re-login at most until T+48h; its last token,
//! minted just before that, dies by T+72h. Measured on calmecacpilli: a mirror
//! up from 2026-11-28T20:42Z failed re-login "invalid role or secret ID" at
//! 2026-12-01T19:23Z, its retries tripped Vault's AppRole lockout, and every
//! forge push was rejected for ~3 days. Order 828-k3mq stopped DESTROYING a
//! live mirror's SecretID; the TTL is a second clock nothing watched.
//!
//! WHAT. Two pure halves, both testable without Vault or podman:
//!
//! * [`rotation_decision`] — given when the material was issued and "now" (an
//!   injected clock), rotate once `age >= secret_id_ttl - token_max_ttl`. At
//!   that point the Agent's NEXT re-login may already fall after the SecretID
//!   expires, so waiting any longer can strand the mirror.
//! * [`retire_superseded`] — destroy the superseded accessors ONLY after the
//!   replacement container's Agent has been observed holding a token. An
//!   unobserved token keeps the old material (leak-not-destroy, bounded by the
//!   48h server TTL) — the 828-k3mq rule applied to rotation.
//!
//! The caller (the ensure path shared by `--ensure-enclave`, the tray tick and
//! lane launch) reads the issue time from the mirror container, recreates the
//! mirror when the decision is `Rotate` and no sibling lane depends on it, and
//! feeds the accessors it recorded on the old container to `retire_superseded`.
//!
//! @trace spec:tillandsias-vault, spec:git-mirror-service

use crate::mirror_auth_repair::{FailureClass, StepError, redact_secrets};

/// Container label carrying the unix time the mirror's AppRole SecretID was
/// issued. Recorded at create time; the container's own `Created` time is the
/// fallback for mirrors launched before this label existed (material is minted
/// seconds before the create, far inside the 24h decision window).
pub(crate) const ISSUED_AT_LABEL: &str = "tillandsias.approle-issued-at";

/// Container label carrying the NON-secret `role=accessor` pairs of the
/// material the mirror was launched with, comma-separated. Accessors can
/// destroy a SecretID but cannot log in; the SecretID itself never leaves its
/// Podman secret.
pub(crate) const ACCESSORS_LABEL: &str = "tillandsias.approle-accessors";

/// The rotate/keep verdict for a running mirror's AppRole material.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RotationDecision {
    /// Material is young enough that the Agent's next re-login still lands
    /// inside the SecretID TTL. `remaining_secs` is time until rotation is due.
    Fresh { remaining_secs: u64 },
    /// `age >= secret_id_ttl - token_max_ttl`: recreate with fresh material.
    Rotate { age_secs: u64 },
    /// The issue time could not be read (or lies in the future). Never rotate
    /// on a guess: recreating a mirror is disruptive, and the Agent-unauthenticated
    /// repair (2568-ut8k) still covers a mirror that really did lose auth.
    Unknown,
}

/// Decide whether a mirror whose material was issued at `issued_at_unix` must
/// be rotated at `now_unix`.
pub(crate) fn rotation_decision(
    issued_at_unix: Option<i64>,
    now_unix: i64,
    secret_id_ttl_secs: u64,
    token_max_ttl_secs: u64,
) -> RotationDecision {
    let Some(issued) = issued_at_unix else {
        return RotationDecision::Unknown;
    };
    if issued <= 0 || now_unix < issued {
        return RotationDecision::Unknown;
    }
    let age_secs = (now_unix - issued) as u64;
    // A misconfigured pair (max_ttl >= ttl) means "rotate immediately", which
    // is the safe direction: the Agent could never re-login in time.
    let due_at = secret_id_ttl_secs.saturating_sub(token_max_ttl_secs);
    if age_secs >= due_at {
        RotationDecision::Rotate { age_secs }
    } else {
        RotationDecision::Fresh {
            remaining_secs: due_at - age_secs,
        }
    }
}

/// What `podman inspect` told us about a running mirror's material.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub(crate) struct MirrorMaterialRecord {
    pub issued_at_unix: Option<i64>,
    /// `(role, accessor)` pairs recorded at create time; empty for mirrors
    /// launched before the label existed (their accessors stay bounded by TTL).
    pub accessors: Vec<(String, String)>,
}

/// The inspect `--format` whose output [`parse_material_record`] reads: three
/// `|`-separated fields — the issued-at label, `.Created.Unix`, the accessors
/// label. A missing label renders as `<no value>` under Go templates.
pub(crate) fn material_inspect_format() -> String {
    format!(
        "{{{{index .Config.Labels \"{ISSUED_AT_LABEL}\"}}}}|{{{{.Created.Unix}}}}|{{{{index .Config.Labels \"{ACCESSORS_LABEL}\"}}}}"
    )
}

fn label_value(raw: &str) -> Option<&str> {
    let raw = raw.trim();
    if raw.is_empty() || raw == "<no value>" {
        None
    } else {
        Some(raw)
    }
}

/// Parse [`material_inspect_format`] output. Anything malformed degrades to
/// `None`/empty, which [`rotation_decision`] reads as `Unknown` — never as a
/// reason to recreate.
pub(crate) fn parse_material_record(stdout: &str) -> MirrorMaterialRecord {
    let line = stdout.lines().next().unwrap_or_default();
    let mut fields = line.splitn(3, '|');
    let label = fields.next().and_then(label_value);
    let created = fields.next().and_then(label_value);
    let accessors = fields.next().and_then(label_value);
    let parse_ts = |s: &str| s.parse::<i64>().ok().filter(|t| *t > 0);
    let issued_at_unix = label
        .and_then(parse_ts)
        .or_else(|| created.and_then(parse_ts));
    MirrorMaterialRecord {
        issued_at_unix,
        accessors: accessors.map(parse_accessors).unwrap_or_default(),
    }
}

/// Render `(role, accessor)` pairs for [`ACCESSORS_LABEL`].
pub(crate) fn render_accessors(pairs: &[(String, String)]) -> String {
    pairs
        .iter()
        .map(|(role, accessor)| format!("{role}={accessor}"))
        .collect::<Vec<_>>()
        .join(",")
}

fn parse_accessors(raw: &str) -> Vec<(String, String)> {
    raw.split(',')
        .filter_map(|pair| {
            let (role, accessor) = pair.trim().split_once('=')?;
            let ok = |s: &str| {
                !s.is_empty()
                    && s.chars()
                        .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
            };
            (ok(role) && ok(accessor)).then(|| (role.to_string(), accessor.to_string()))
        })
        .collect()
}

/// Outcome of [`retire_superseded`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum RetireOutcome {
    /// Every superseded accessor was destroyed.
    Destroyed(usize),
    /// Some destroys failed; the failed ones stay bounded by the server TTL.
    Partial { destroyed: usize, failed: usize },
    /// The replacement Agent was not observed holding a token, so nothing was
    /// destroyed (leak-not-destroy, order 828-k3mq).
    KeptUnobserved(usize),
}

/// Destroy superseded accessors, but only once the replacement's token is
/// observed. `destroy` is injected so the ordering is pinned without Vault.
pub(crate) async fn retire_superseded<F, Fut>(
    new_token_observed: bool,
    superseded: Vec<(String, String)>,
    mut destroy: F,
) -> RetireOutcome
where
    F: FnMut(String, String) -> Fut,
    Fut: std::future::Future<Output = Result<(), String>>,
{
    if !new_token_observed {
        return RetireOutcome::KeptUnobserved(superseded.len());
    }
    let (mut destroyed, mut failed) = (0usize, 0usize);
    for (role, accessor) in superseded {
        match destroy(role, accessor).await {
            Ok(()) => destroyed += 1,
            Err(_) => failed += 1,
        }
    }
    if failed == 0 {
        RetireOutcome::Destroyed(destroyed)
    } else {
        RetireOutcome::Partial { destroyed, failed }
    }
}

/// What a rotation touches on the `--ensure-enclave` path. The real side lives
/// in `main.rs` (`MirrorAuthRepairOps`); tests drive a fake so the ordering
/// (lanes, then recreate, then retire) and the failure classes are pinned
/// without Vault or podman.
pub(crate) trait RotationOps {
    /// Names of live lanes that use the mirror stack; empty means none.
    fn live_lanes(&mut self) -> Result<Vec<String>, StepError>;
    /// Remove and recreate the mirror with fresh material, volume kept.
    fn recreate_mirror(&mut self, project: &str) -> Result<(), StepError>;
    /// Retire the superseded accessors once the new Agent holds a token.
    fn retire(&mut self, project: &str, superseded: Vec<(String, String)>) -> RetireOutcome;
}

/// Outcome of [`rotate_mirror`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum RotationOutcome {
    /// Fresh or unknown: nothing to do.
    NotDue(RotationDecision),
    /// Recreated with fresh material; how the old material was retired.
    Rotated(RetireOutcome),
    /// Not rotated this run; the next ensure retries. The mirror still works.
    Deferred(String),
    /// Not rotated; only the operator can fix it. Re-evaluated next run.
    Refused(String),
}

impl RotationOutcome {
    pub(crate) fn line(&self, project: &str) -> String {
        match self {
            Self::NotDue(d) => format!("ok:mirror-approle-rotation:{project}:not-due ({d:?})"),
            Self::Rotated(r) => format!("ok:mirror-approle-rotated:{project} (retire: {r:?})"),
            Self::Deferred(l) | Self::Refused(l) => l.clone(),
        }
    }
}

/// Rotate one running mirror's AppRole material when it is due and no live
/// lane depends on the mirror. Nothing is recorded between runs: a deferred
/// rotation is simply re-decided by the next ensure.
pub(crate) fn rotate_mirror(
    project: &str,
    record: &MirrorMaterialRecord,
    now_unix: i64,
    secret_id_ttl_secs: u64,
    token_max_ttl_secs: u64,
    ops: &mut dyn RotationOps,
) -> RotationOutcome {
    let decision = rotation_decision(
        record.issued_at_unix,
        now_unix,
        secret_id_ttl_secs,
        token_max_ttl_secs,
    );
    let RotationDecision::Rotate { age_secs } = decision else {
        return RotationOutcome::NotDue(decision);
    };
    let ctx = RotationCtx {
        project,
        age_secs,
        secret_id_ttl_secs,
        token_max_ttl_secs,
    };
    match ops.live_lanes() {
        Ok(lanes) if !lanes.is_empty() => {
            return ctx.failure(&StepError {
                class: FailureClass::LanesLive,
                detail: format!("live lanes: {}", lanes.join(",")),
            });
        }
        Ok(_) => {}
        Err(e) => return ctx.failure(&e),
    }
    if let Err(e) = ops.recreate_mirror(project) {
        return ctx.failure(&e);
    }
    RotationOutcome::Rotated(ops.retire(project, record.accessors.clone()))
}

struct RotationCtx<'a> {
    project: &'a str,
    age_secs: u64,
    secret_id_ttl_secs: u64,
    token_max_ttl_secs: u64,
}

impl RotationCtx<'_> {
    fn failure(&self, e: &StepError) -> RotationOutcome {
        let class = e.class;
        let detail = redact_secrets(&e.detail);
        let state = format!(
            "the mirror's Vault AppRole material is {}h old (rotation due at {}h, SecretID \
             expires at {}h)",
            self.age_secs / 3600,
            self.secret_id_ttl_secs
                .saturating_sub(self.token_max_ttl_secs)
                / 3600,
            self.secret_id_ttl_secs / 3600,
        );
        let (why, remedy) = match class {
            FailureClass::Outage => (
                "and the rotation hit an outage (Vault or podman did not answer)",
                "nothing to do by hand: the next `tillandsias --ensure-enclave` or forge launch \
                 retries; if it repeats, check `podman ps` for tillandsias-vault",
            ),
            FailureClass::LanesLive => (
                "but live lanes use the mirror and recreating it would cut their clones \
                 (order 443)",
                "let the lanes finish; the next `tillandsias --ensure-enclave` or forge launch \
                 with no live lane rotates it",
            ),
            FailureClass::Unrecognised => (
                "and the rotation failed in a way not recognised (logged redacted here)",
                "the next `tillandsias --ensure-enclave` retries; if it repeats, report this line",
            ),
            FailureClass::AuthRefused => (
                "and Vault refused the tray's own credential, so fresh AppRole material cannot \
                 be issued",
                "operator: check that tillandsias-vault is the instance this tray initialised \
                 (`tillandsias --init`), then re-run `tillandsias --ensure-enclave`; do NOT run \
                 GitHub Login, the GitHub credential is not what failed",
            ),
            FailureClass::NoCredential => (
                "and the tray holds no Vault root credential to issue fresh AppRole material",
                "operator: unlock the login keyring (it holds the Vault root token) or restore \
                 the tray's Vault pairing with `tillandsias --init`, then re-run \
                 `tillandsias --ensure-enclave`; do NOT run GitHub Login",
            ),
        };
        let verb = if class.needs_operator() {
            "refused"
        } else {
            "deferred"
        };
        let line = format!(
            "{verb}:mirror-approle-rotation:{}:{}\n  why: {state} {why} ({detail}).\n  remedy: {remedy}.",
            self.project,
            class.token()
        );
        if class.needs_operator() {
            RotationOutcome::Refused(line)
        } else {
            RotationOutcome::Deferred(line)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const TTL: u64 = 48 * 3600;
    const MAX_TTL: u64 = 24 * 3600;
    const T0: i64 = 1_764_362_520; // 2025-11-28T20:42:00Z, any fixed instant

    #[test]
    fn mirror_approle_rotation_aged_24h01m_is_rotated() {
        // RED-FIRST arm: before 2568-yu6q nothing looked at the age at all —
        // a mirror 24h01m old was reused untouched.
        let now = T0 + 24 * 3600 + 60;
        assert_eq!(
            rotation_decision(Some(T0), now, TTL, MAX_TTL),
            RotationDecision::Rotate {
                age_secs: 24 * 3600 + 60
            }
        );
    }

    #[test]
    fn mirror_approle_rotation_boundary_arms() {
        let due = T0 + (TTL - MAX_TTL) as i64;
        assert_eq!(
            rotation_decision(Some(T0), due - 1, TTL, MAX_TTL),
            RotationDecision::Fresh { remaining_secs: 1 },
            "-1s before the boundary stays fresh"
        );
        assert!(
            matches!(
                rotation_decision(Some(T0), due, TTL, MAX_TTL),
                RotationDecision::Rotate { .. }
            ),
            "+0s at the boundary rotates"
        );
    }

    #[test]
    fn mirror_approle_rotation_never_rotates_on_an_unknown_clock() {
        assert_eq!(
            rotation_decision(None, T0, TTL, MAX_TTL),
            RotationDecision::Unknown
        );
        assert_eq!(
            rotation_decision(Some(T0 + 10), T0, TTL, MAX_TTL),
            RotationDecision::Unknown,
            "issued in the future (clock skew) is not a reason to recreate"
        );
        assert_eq!(
            rotation_decision(Some(0), T0, TTL, MAX_TTL),
            RotationDecision::Unknown
        );
    }

    #[test]
    fn mirror_approle_rotation_misconfigured_ttls_rotate_immediately() {
        assert!(matches!(
            rotation_decision(Some(T0), T0, MAX_TTL, TTL),
            RotationDecision::Rotate { age_secs: 0 }
        ));
    }

    #[test]
    fn mirror_approle_rotation_ttls_match_the_issued_material() {
        // The decision constants must be the ones the role is actually
        // provisioned with, or the window silently drifts.
        assert_eq!(
            tillandsias_vault_client::APPROLE_AGENT_SECRET_ID_TTL_SECS,
            TTL
        );
        assert_eq!(
            tillandsias_vault_client::APPROLE_AGENT_SECRET_ID_TTL,
            format!("{}h", TTL / 3600)
        );
        assert_eq!(crate::vault_bootstrap::APPROLE_TOKEN_MAX_TTL_SECS, MAX_TTL);
    }

    #[test]
    fn mirror_approle_rotation_parses_inspect_output() {
        let label_wins = parse_material_record("1700000000|1600000000|git-mirror-agent=abc-1\n");
        assert_eq!(label_wins.issued_at_unix, Some(1_700_000_000));
        assert_eq!(
            label_wins.accessors,
            vec![("git-mirror-agent".to_string(), "abc-1".to_string())]
        );
        let created_fallback = parse_material_record("<no value>|1600000000|<no value>");
        assert_eq!(created_fallback.issued_at_unix, Some(1_600_000_000));
        assert!(created_fallback.accessors.is_empty());
        // Malformed / mock output never yields a timestamp.
        assert_eq!(parse_material_record("").issued_at_unix, None);
        assert_eq!(
            parse_material_record("garbage").issued_at_unix,
            None,
            "negative control: a non-numeric field is not a clock"
        );
        // Accessor pairs with shell/format metacharacters are dropped.
        assert!(
            parse_material_record("1|1|role=a;b,x=$(y)")
                .accessors
                .is_empty()
        );
        let pairs = vec![
            ("git-mirror-agent".to_string(), "a1".to_string()),
            ("host-signer-m1".to_string(), "b2".to_string()),
        ];
        let rendered = render_accessors(&pairs);
        assert_eq!(
            parse_material_record(&format!("1|1|{rendered}")).accessors,
            pairs
        );
        let fmt = material_inspect_format();
        assert!(fmt.contains(ISSUED_AT_LABEL) && fmt.contains("{{.Created.Unix}}"));
    }

    fn block_on<F: std::future::Future>(f: F) -> F::Output {
        tokio::runtime::Builder::new_current_thread()
            .build()
            .expect("runtime")
            .block_on(f)
    }

    #[test]
    fn mirror_approle_rotation_destroys_old_accessor_only_after_new_token() {
        let old = vec![("git-mirror-agent".to_string(), "old-acc".to_string())];
        // Fake Vault: records every destroy.
        let calls = std::cell::RefCell::new(Vec::<String>::new());
        let destroy = |role: String, acc: String| {
            calls.borrow_mut().push(format!("{role}={acc}"));
            async { Ok(()) }
        };
        let kept = block_on(retire_superseded(false, old.clone(), destroy));
        assert_eq!(kept, RetireOutcome::KeptUnobserved(1));
        assert!(
            calls.borrow().is_empty(),
            "no destroy before the new token is observed"
        );
        let done = block_on(retire_superseded(true, old, destroy));
        assert_eq!(done, RetireOutcome::Destroyed(1));
        assert_eq!(*calls.borrow(), vec!["git-mirror-agent=old-acc"]);
    }

    #[test]
    fn mirror_approle_rotation_counts_failed_destroys() {
        let old = vec![
            ("r".to_string(), "a".to_string()),
            ("r".to_string(), "b".to_string()),
        ];
        let out = block_on(retire_superseded(true, old, |_r, acc| async move {
            if acc == "a" {
                Ok(())
            } else {
                Err("vault unreachable".to_string())
            }
        }));
        assert_eq!(
            out,
            RetireOutcome::Partial {
                destroyed: 1,
                failed: 1
            }
        );
    }
    /// Fake ops: records the call order; each step's result is scripted.
    struct FakeOps {
        calls: Vec<String>,
        lanes: Result<Vec<String>, StepError>,
        recreate: Result<(), StepError>,
        observed: bool,
    }

    impl FakeOps {
        fn healthy() -> Self {
            Self {
                calls: Vec::new(),
                lanes: Ok(Vec::new()),
                recreate: Ok(()),
                observed: true,
            }
        }
    }

    impl RotationOps for FakeOps {
        fn live_lanes(&mut self) -> Result<Vec<String>, StepError> {
            self.calls.push("lanes".into());
            self.lanes.clone()
        }
        fn recreate_mirror(&mut self, project: &str) -> Result<(), StepError> {
            self.calls.push(format!("recreate:{project}"));
            self.recreate.clone()
        }
        fn retire(&mut self, _project: &str, superseded: Vec<(String, String)>) -> RetireOutcome {
            self.calls.push(format!("retire:{}", superseded.len()));
            if self.observed {
                RetireOutcome::Destroyed(superseded.len())
            } else {
                RetireOutcome::KeptUnobserved(superseded.len())
            }
        }
    }

    fn aged_record() -> MirrorMaterialRecord {
        MirrorMaterialRecord {
            issued_at_unix: Some(T0),
            accessors: vec![("git-mirror-agent".to_string(), "old-acc".to_string())],
        }
    }

    const AGED: i64 = T0 + 24 * 3600 + 60;

    #[test]
    fn mirror_approle_rotation_ensure_rotates_in_order() {
        let mut ops = FakeOps::healthy();
        let out = rotate_mirror("p", &aged_record(), AGED, TTL, MAX_TTL, &mut ops);
        assert_eq!(out, RotationOutcome::Rotated(RetireOutcome::Destroyed(1)));
        assert_eq!(ops.calls, vec!["lanes", "recreate:p", "retire:1"]);
        assert!(out.line("p").starts_with("ok:mirror-approle-rotated:p"));
    }

    #[test]
    fn mirror_approle_rotation_ensure_fresh_touches_nothing() {
        let mut ops = FakeOps::healthy();
        let out = rotate_mirror("p", &aged_record(), T0 + 3600, TTL, MAX_TTL, &mut ops);
        assert!(matches!(
            out,
            RotationOutcome::NotDue(RotationDecision::Fresh { .. })
        ));
        assert!(ops.calls.is_empty());
    }

    #[test]
    fn mirror_approle_rotation_ensure_defers_under_live_lanes() {
        let mut ops = FakeOps::healthy();
        ops.lanes = Ok(vec!["tillandsias-p-forge".into()]);
        let out = rotate_mirror("p", &aged_record(), AGED, TTL, MAX_TTL, &mut ops);
        let RotationOutcome::Deferred(line) = out else {
            panic!("expected deferred, got {out:?}");
        };
        assert!(line.starts_with("deferred:mirror-approle-rotation:p:lanes-live"));
        assert!(line.contains("why:") && line.contains("remedy:"));
        assert_eq!(ops.calls, vec!["lanes"], "never recreated under a lane");
    }

    #[test]
    fn mirror_approle_rotation_ensure_outage_defers_then_retries() {
        let mut ops = FakeOps::healthy();
        ops.recreate = Err(StepError::from_message(
            "vault network error: connection refused",
        ));
        let out = rotate_mirror("p", &aged_record(), AGED, TTL, MAX_TTL, &mut ops);
        let RotationOutcome::Deferred(line) = &out else {
            panic!("an outage is never a stop: {out:?}");
        };
        assert!(line.starts_with("deferred:mirror-approle-rotation:p:outage"));
        assert_eq!(
            ops.calls,
            vec!["lanes", "recreate:p"],
            "no retire after a failed recreate"
        );
        // Nothing is recorded between runs: the next ensure re-decides and rotates.
        ops.recreate = Ok(());
        ops.calls.clear();
        let again = rotate_mirror("p", &aged_record(), AGED + 600, TTL, MAX_TTL, &mut ops);
        assert_eq!(again, RotationOutcome::Rotated(RetireOutcome::Destroyed(1)));
    }

    #[test]
    fn mirror_approle_rotation_ensure_tells_auth_refusal_from_outage() {
        let mut ops = FakeOps::healthy();
        ops.recreate = Err(StepError::from_message("vault unauthorized: HTTP 403"));
        let out = rotate_mirror("p", &aged_record(), AGED, TTL, MAX_TTL, &mut ops);
        let RotationOutcome::Refused(line) = &out else {
            panic!("an auth refusal needs the operator: {out:?}");
        };
        assert!(line.starts_with("refused:mirror-approle-rotation:p:auth-refused"));
        assert!(line.contains("do NOT run GitHub Login"));
        // Listing outage is an outage, not a refusal.
        let mut ops = FakeOps::healthy();
        ops.lanes = Err(StepError::from_message(
            "container listing failed: timed out",
        ));
        assert!(matches!(
            rotate_mirror("p", &aged_record(), AGED, TTL, MAX_TTL, &mut ops),
            RotationOutcome::Deferred(_)
        ));
    }

    #[test]
    fn mirror_approle_rotation_ensure_unrecognised_is_redacted_and_retried() {
        let mut ops = FakeOps::healthy();
        ops.recreate = Err(StepError::from_message(
            "weird failure hvs.AAAAAAAAAAAAAAAAAAAAAAAAAAAA 0b1c2d3e-1111-2222-3333-444455556666",
        ));
        let out = rotate_mirror("p", &aged_record(), AGED, TTL, MAX_TTL, &mut ops);
        let RotationOutcome::Deferred(line) = &out else {
            panic!("unrecognised retries: {out:?}");
        };
        assert!(line.starts_with("deferred:mirror-approle-rotation:p:unrecognised"));
        assert!(!line.contains("hvs.AAAA") && !line.contains("0b1c2d3e-1111"));
        assert!(line.contains("<redacted>"));
        assert!(!line.contains("GitHub Login"), "not a GitHub problem");
    }

    #[test]
    fn mirror_approle_rotation_ensure_unobserved_token_keeps_old_material() {
        let mut ops = FakeOps::healthy();
        ops.observed = false;
        let out = rotate_mirror("p", &aged_record(), AGED, TTL, MAX_TTL, &mut ops);
        assert_eq!(
            out,
            RotationOutcome::Rotated(RetireOutcome::KeptUnobserved(1))
        );
    }
}
