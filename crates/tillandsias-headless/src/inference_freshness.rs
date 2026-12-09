//! Retire a stale or exited `tillandsias-inference` container on ensure
//! (order 2656-qc8s).
//!
//! WHY. Only a forge launch (`ensure_inference_for_launch`) ever started the
//! inference container, and it reuses whatever is RUNNING without asking which
//! build that is. Measured on macuahuitl 2026-12-08: the container sat
//! Exited(143) for 46 h, because nothing but a forge launch recreates it, and a
//! container left running across an upgrade keeps serving the old image
//! forever. `tillandsias --ensure-enclave` is the restore path the health guard
//! names, so it now asks here: an exited container, or one running an image
//! other than this build's `localhost/tillandsias-inference:v<VERSION>`, is
//! removed so the shared start path recreates it. A running current one is
//! never touched (a sibling forge may be mid-turn on its loaded models), and an
//! absent one is left to the forge launch, exactly as before.
//!
//! On ensure only, never on a timer: one `podman inspect` per ensure.
//!
//! "Current" is the same fact the launch path uses to pick the image:
//! the versioned image tag for this build (`versioned_image_tag` in main.rs), compared against the
//! container's `{{.ImageName}}`.
//!
//! @trace order:2656-qc8s

/// One bounded podman call through the crate's podman seam
/// (`TILLANDSIAS_PODMAN_BIN`, serialised in tests by
/// `runtime_assets::podman_seam_lock`). `Err` only when podman could not be
/// run at all; a non-zero exit is an `Ok` output for the caller to read.
fn podman_output(args: &[&str]) -> Result<std::process::Output, String> {
    let mut cmd = crate::podman_command();
    cmd.args(args);
    cmd.output_bounded(tillandsias_podman::OperationKind::Container.default_budget())
        .map_err(|e| e.to_string())
}

pub(crate) const INFERENCE_CONTAINER: &str = "tillandsias-inference";

/// What `podman inspect` says about the inference container, relative to the
/// image this build would run.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum InferenceState {
    /// No container by that name: left to the forge launch.
    Absent,
    /// Running this build's image: untouched.
    Current,
    /// Present but not running (created, exited, stopped, ...): recreate.
    NotRunning { status: String },
    /// Running another build's image: recreate.
    OldVersion { image: String },
    /// podman did not answer readably: do nothing, say so.
    Unknown,
}

impl InferenceState {
    pub(crate) fn needs_recreate(&self) -> bool {
        matches!(self, Self::NotRunning { .. } | Self::OldVersion { .. })
    }

    /// The token printed on the `ok:inference-ensured:` line.
    pub(crate) fn token(&self) -> &'static str {
        match self {
            Self::Absent => "absent",
            Self::Current => "current",
            Self::NotRunning { .. } => "not-running",
            Self::OldVersion { .. } => "old-version",
            Self::Unknown => "unknown",
        }
    }
}

/// Classify one `{{.State.Status}}|{{.ImageName}}` inspect line. Pure.
pub(crate) fn classify(inspect_line: &str, want_image: &str) -> InferenceState {
    let line = inspect_line.trim();
    let Some((status, image)) = line.split_once('|') else {
        return InferenceState::Unknown;
    };
    let (status, image) = (status.trim(), image.trim());
    if status.is_empty() {
        return InferenceState::Unknown;
    }
    if status != "running" {
        return InferenceState::NotRunning {
            status: status.to_string(),
        };
    }
    if image != want_image {
        return InferenceState::OldVersion {
            image: image.to_string(),
        };
    }
    InferenceState::Current
}

/// Inspect the inference container through the podman seam.
pub(crate) fn inspect_inference(want_image: &str) -> InferenceState {
    let Ok(out) = podman_output(&[
        "inspect",
        "--format",
        "{{.State.Status}}|{{.ImageName}}",
        INFERENCE_CONTAINER,
    ]) else {
        return InferenceState::Unknown;
    };
    if out.status.success() {
        return classify(&String::from_utf8_lossy(&out.stdout), want_image);
    }
    if crate::vault_bootstrap::inspect_says_absent(&String::from_utf8_lossy(&out.stderr)) {
        InferenceState::Absent
    } else {
        InferenceState::Unknown
    }
}

/// Inspect, and remove the container when it is exited or another build's.
/// Returns the state found and whether the removal succeeded (`true` when no
/// removal was needed). The caller recreates through the launch path.
pub(crate) fn retire_stale_inference(want_image: &str) -> (InferenceState, bool) {
    let state = inspect_inference(want_image);
    if !state.needs_recreate() {
        return (state, true);
    }
    let removed = podman_output(&["rm", "--force", "--time", "10", INFERENCE_CONTAINER])
        .map(|o| o.status.success())
        .unwrap_or(false);
    (state, removed)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    const WANT: &str = "localhost/tillandsias-inference:v0.5.1.2";

    #[test]
    fn classify_names_each_state() {
        assert_eq!(
            classify("running|localhost/tillandsias-inference:v0.5.1.2\n", WANT),
            InferenceState::Current
        );
        assert_eq!(
            classify("exited|localhost/tillandsias-inference:v0.5.1.2", WANT),
            InferenceState::NotRunning {
                status: "exited".into()
            }
        );
        assert_eq!(
            classify("running|localhost/tillandsias-inference:v0.5.1.1", WANT),
            InferenceState::OldVersion {
                image: "localhost/tillandsias-inference:v0.5.1.1".into()
            }
        );
        assert_eq!(classify("", WANT), InferenceState::Unknown);
        assert_eq!(classify("garbage", WANT), InferenceState::Unknown);
    }

    /// A fake podman that answers inspect with `$FAKE_INSPECT` (or a
    /// "no such container" refusal when it is `absent`) and logs every call.
    struct FakePodman {
        _dir: tempfile::TempDir,
        log: std::path::PathBuf,
        prev: Option<std::ffi::OsString>,
    }

    impl FakePodman {
        fn new(inspect: &str) -> Self {
            let dir = tempfile::tempdir().expect("scratch");
            let log = dir.path().join("calls.log");
            let bin = dir.path().join("podman");
            let answer = if inspect == "absent" {
                "echo 'Error: no such object: \"tillandsias-inference\"' >&2; exit 125".to_string()
            } else {
                format!("printf '%s\\n' '{inspect}'")
            };
            std::fs::write(
                &bin,
                format!(
                    "#!/bin/sh\nprintf '%s\\n' \"$*\" >> '{}'\ncase \"$1\" in\n  inspect) {answer} ;;\n  rm) exit 0 ;;\nesac\nexit 0\n",
                    log.display()
                ),
            )
            .expect("write fake podman");
            std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).expect("chmod");
            let prev = std::env::var_os("TILLANDSIAS_PODMAN_BIN");
            unsafe { std::env::set_var("TILLANDSIAS_PODMAN_BIN", &bin) };
            FakePodman {
                _dir: dir,
                log,
                prev,
            }
        }

        fn calls(&self) -> String {
            std::fs::read_to_string(&self.log).unwrap_or_default()
        }
    }

    impl Drop for FakePodman {
        fn drop(&mut self) {
            unsafe {
                match self.prev.take() {
                    Some(v) => std::env::set_var("TILLANDSIAS_PODMAN_BIN", v),
                    None => std::env::remove_var("TILLANDSIAS_PODMAN_BIN"),
                }
            }
        }
    }

    #[test]
    fn an_exited_container_is_removed_for_recreation() {
        let _seam = crate::runtime_assets::podman_seam_lock();
        let _env = crate::runtime_assets::env_lock();
        let fake = FakePodman::new("exited|localhost/tillandsias-inference:v0.5.1.2");
        let (state, removed) = retire_stale_inference(WANT);
        assert_eq!(
            state,
            InferenceState::NotRunning {
                status: "exited".into()
            }
        );
        assert!(removed);
        assert!(
            fake.calls()
                .contains("rm --force --time 10 tillandsias-inference"),
            "an exited container must be removed so ensure recreates it; calls: {}",
            fake.calls()
        );
    }

    #[test]
    fn an_old_version_container_is_removed_for_recreation() {
        let _seam = crate::runtime_assets::podman_seam_lock();
        let _env = crate::runtime_assets::env_lock();
        let fake = FakePodman::new("running|localhost/tillandsias-inference:v0.5.1.1");
        let (state, removed) = retire_stale_inference(WANT);
        assert!(
            matches!(state, InferenceState::OldVersion { .. }),
            "{state:?}"
        );
        assert!(removed);
        assert!(
            fake.calls()
                .contains("rm --force --time 10 tillandsias-inference")
        );
    }

    #[test]
    fn a_running_current_container_is_untouched() {
        let _seam = crate::runtime_assets::podman_seam_lock();
        let _env = crate::runtime_assets::env_lock();
        let fake = FakePodman::new("running|localhost/tillandsias-inference:v0.5.1.2");
        let (state, removed) = retire_stale_inference(WANT);
        assert_eq!(state, InferenceState::Current);
        assert!(removed);
        assert!(
            !fake.calls().lines().any(|l| l.starts_with("rm ")),
            "a running current container must never be removed; calls: {}",
            fake.calls()
        );
    }

    #[test]
    fn an_absent_container_is_left_to_the_forge_launch() {
        let _seam = crate::runtime_assets::podman_seam_lock();
        let _env = crate::runtime_assets::env_lock();
        let fake = FakePodman::new("absent");
        let (state, _) = retire_stale_inference(WANT);
        assert_eq!(state, InferenceState::Absent);
        assert!(!fake.calls().lines().any(|l| l.starts_with("rm ")));
    }
}
