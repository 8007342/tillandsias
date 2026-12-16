//! Pure registered-distro exec-probe safety policy.
//!
//! Kept platform-independent so Linux CI can execute every transition even
//! though the WSL process wiring in `wsl_lifecycle.rs` is Windows-only.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum DistroExecProbeClass {
    Healthy,
    DistroFailure,
    ServiceFailure,
    /// WSL reports the distro's virtual disk corrupted (order 2887-suki).
    DiskCorrupted,
    Timeout,
    InfrastructureFailure,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum DistroExecProbeAttempt {
    Initial,
    AfterShutdownRecovery,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum DistroExecProbeDecision {
    UseRegistered,
    RecoverAndRetry,
    ReprovisionDamaged,
    FailNonDestructively,
}

/// Classify a completed non-zero `wsl.exe` probe.
///
/// A non-zero status is distro-damage evidence only after a separate WSL
/// service probe succeeds and the exec stderr carries no known service-wedge
/// marker. The marker check remains authoritative even if the independent
/// sanity probe races and happens to pass.
///
/// BOTH streams are read (order 2887-suki): wsl.exe prints its own errors on
/// stdout and can leave stderr empty, and reading stderr alone called a
/// corrupted disk distro damage, which unregisters the distro and deletes the
/// disk with whatever unpushed work it holds.
pub(crate) fn classify_nonzero_distro_exec(
    stdout: &str,
    stderr: &str,
    wsl_service_sane: bool,
) -> DistroExecProbeClass {
    // The NUL scrub is DELIBERATELY KEPT after the 2026-08-17 `WSL_UTF8=1`
    // change removed its siblings. This is the last check before a
    // DESTRUCTIVE disposition: if a marker fails to match, the caller may
    // classify a service wedge as distro damage and authorize a reprovision.
    // The cost of the scrub is one allocation on an error path; the cost of a
    // missed match is a wiped guest. Asymmetric, so it stays.
    let normalized = format!("{stdout}\n{stderr}")
        .replace('\0', "")
        .to_ascii_uppercase();
    if normalized.contains("WSL_E_DISK_CORRUPTED") {
        DistroExecProbeClass::DiskCorrupted
    } else if !wsl_service_sane
        || normalized.contains("WSL/SERVICE")
        || normalized.contains("E_UNEXPECTED")
    {
        DistroExecProbeClass::ServiceFailure
    } else {
        DistroExecProbeClass::DistroFailure
    }
}

/// Pure safety state machine for the registered-distro integrity probe.
///
/// A timeout or explicit WSL-service failure gets exactly one recovery
/// attempt and one retry. The retry may authorize reprovisioning only after a
/// non-zero distro exec whose independent service check is sane. A second
/// timeout/service failure, or an infrastructure failure on either attempt,
/// fails closed without unregistering anything. A corrupted disk fails closed
/// at once: a WSL shutdown cannot repair it, and only the user may discard it.
pub(crate) fn distro_exec_probe_decision(
    attempt: DistroExecProbeAttempt,
    result: DistroExecProbeClass,
) -> DistroExecProbeDecision {
    match (attempt, result) {
        (_, DistroExecProbeClass::Healthy) => DistroExecProbeDecision::UseRegistered,
        (_, DistroExecProbeClass::DistroFailure) => DistroExecProbeDecision::ReprovisionDamaged,
        (
            DistroExecProbeAttempt::Initial,
            DistroExecProbeClass::Timeout | DistroExecProbeClass::ServiceFailure,
        ) => DistroExecProbeDecision::RecoverAndRetry,
        (
            DistroExecProbeAttempt::AfterShutdownRecovery,
            DistroExecProbeClass::Timeout | DistroExecProbeClass::ServiceFailure,
        )
        | (_, DistroExecProbeClass::InfrastructureFailure | DistroExecProbeClass::DiskCorrupted) => {
            DistroExecProbeDecision::FailNonDestructively
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn probe_decision_table_is_bounded_and_non_destructive() {
        use DistroExecProbeAttempt::{AfterShutdownRecovery, Initial};
        use DistroExecProbeClass::{
            DiskCorrupted, DistroFailure, Healthy, InfrastructureFailure, ServiceFailure, Timeout,
        };
        use DistroExecProbeDecision::{
            FailNonDestructively, RecoverAndRetry, ReprovisionDamaged, UseRegistered,
        };

        let cases = [
            (Initial, Healthy, UseRegistered),
            (Initial, DistroFailure, ReprovisionDamaged),
            (Initial, ServiceFailure, RecoverAndRetry),
            (Initial, Timeout, RecoverAndRetry),
            (Initial, InfrastructureFailure, FailNonDestructively),
            (Initial, DiskCorrupted, FailNonDestructively),
            (AfterShutdownRecovery, DiskCorrupted, FailNonDestructively),
            (AfterShutdownRecovery, Healthy, UseRegistered),
            (AfterShutdownRecovery, DistroFailure, ReprovisionDamaged),
            (AfterShutdownRecovery, ServiceFailure, FailNonDestructively),
            (AfterShutdownRecovery, Timeout, FailNonDestructively),
            (
                AfterShutdownRecovery,
                InfrastructureFailure,
                FailNonDestructively,
            ),
        ];

        for (attempt, result, expected) in cases {
            assert_eq!(
                distro_exec_probe_decision(attempt, result),
                expected,
                "unexpected decision for {attempt:?} + {result:?}"
            );
        }
    }

    #[test]
    fn service_errors_are_never_distro_damage_evidence() {
        assert_eq!(
            classify_nonzero_distro_exec(
                "",
                "Wsl/Service/CreateInstance/CreateVm/HCS/E_UNEXPECTED",
                true,
            ),
            DistroExecProbeClass::ServiceFailure,
            "the motivating E_UNEXPECTED wedge must recover, never unregister"
        );
        assert_eq!(
            classify_nonzero_distro_exec("", "WSL/Service/0x8000ffff", true),
            DistroExecProbeClass::ServiceFailure
        );
        assert_eq!(
            classify_nonzero_distro_exec("", "generic non-zero", false),
            DistroExecProbeClass::ServiceFailure,
            "an independently unhealthy service makes the exec result inconclusive"
        );
        assert_eq!(
            classify_nonzero_distro_exec("", "distro exec failed", true),
            DistroExecProbeClass::DistroFailure,
            "only non-zero + independently sane service may authorize repair"
        );
    }

    /// Order 2887-suki. The exact bytes yolanda's wsl.exe gave on 2026-12-15:
    /// rc 127, the error on stdout, stderr empty.
    #[test]
    fn a_corrupted_disk_reported_on_stdout_never_unregisters() {
        let stdout = "The distribution failed to start because its virtual disk is corrupted.\r\n\
                      Error code: Wsl/Service/CreateInstance/WSL_E_DISK_CORRUPTED\r\n";
        for sane in [true, false] {
            let class = classify_nonzero_distro_exec(stdout, "", sane);
            assert_eq!(class, DistroExecProbeClass::DiskCorrupted);
            for attempt in [
                DistroExecProbeAttempt::Initial,
                DistroExecProbeAttempt::AfterShutdownRecovery,
            ] {
                assert_eq!(
                    distro_exec_probe_decision(attempt, class),
                    DistroExecProbeDecision::FailNonDestructively
                );
            }
        }
        assert_eq!(
            classify_nonzero_distro_exec("", stdout, true),
            DistroExecProbeClass::DiskCorrupted
        );
        assert_eq!(
            classify_nonzero_distro_exec("Wsl/Service/CreateInstance/E_UNEXPECTED", "", true),
            DistroExecProbeClass::ServiceFailure,
            "a service error on stdout is not distro damage either"
        );
    }
}
