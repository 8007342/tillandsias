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
    /// No container by that name: created by `--ensure-enclave` (2975-gvgd).
    Absent,
    /// Running this build's image: untouched.
    Current,
    /// Present but not running (created, exited, stopped, ...): recreate.
    NotRunning { status: String },
    /// Running another build's image: recreate.
    OldVersion { image: String },
    /// podman did not answer readably: refuse by name, never `ok:`
    /// (2975-gvgd). `detail` is a one-line summary of what podman said.
    Unknown { detail: String },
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
            Self::Unknown { .. } => "unknown",
        }
    }
}

/// Classify one `{{.State.Status}}|{{.ImageName}}` inspect line. Pure.
pub(crate) fn classify(inspect_line: &str, want_image: &str) -> InferenceState {
    let line = inspect_line.trim();
    let Some((status, image)) = line.split_once('|') else {
        return unknown(format!("unreadable inspect output: {line}"));
    };
    let (status, image) = (status.trim(), image.trim());
    if status.is_empty() {
        return unknown(format!("empty state in inspect output: {line}"));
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
    // `container inspect`, never a bare `inspect`: with the inference IMAGE
    // present and no container, a bare inspect matches the image and fails on
    // .State, which read as unknown and refused the create (yoga 2026-12-20).
    let out = match podman_output(&[
        "container",
        "inspect",
        "--format",
        "{{.State.Status}}|{{.ImageName}}",
        INFERENCE_CONTAINER,
    ]) {
        Ok(out) => out,
        Err(e) => return unknown(format!("podman could not be run: {e}")),
    };
    if out.status.success() {
        return classify(&String::from_utf8_lossy(&out.stdout), want_image);
    }
    let stderr = String::from_utf8_lossy(&out.stderr);
    if says_absent(&stderr) {
        InferenceState::Absent
    } else {
        unknown(format!(
            "podman inspect exited {}: {}",
            out.status.code().unwrap_or(-1),
            stderr.trim()
        ))
    }
}

/// podman's "this container does not exist" across versions and transports:
/// `no such container`, `no such object`, and the remote/machine wording
/// `no container with name or ID ... found` (2975-gvgd).
fn says_absent(stderr: &str) -> bool {
    crate::vault_bootstrap::inspect_says_absent(stderr)
        || stderr
            .to_ascii_lowercase()
            .contains("no container with name or id")
}

/// An `Unknown` whose detail is one bounded line (it lands in a refusal token).
fn unknown(detail: String) -> InferenceState {
    let one: String = detail
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .chars()
        .take(200)
        .collect();
    InferenceState::Unknown { detail: one }
}

/// The ensure decision for one inspected state (2975-gvgd). `create` runs the
/// normal launch path (same image, network, sockets and names as a forge
/// launch); it is called for an absent container and for one just retired.
/// Running current: untouched. Unknown: a named refusal, never `ok:`.
pub(crate) fn ensure_with<F>(want_image: &str, create: F) -> Result<&'static str, String>
where
    F: FnOnce() -> Result<(), String>,
{
    let (state, removed) = retire_stale_inference(want_image);
    match &state {
        InferenceState::Current => Ok(state.token()),
        InferenceState::Unknown { detail } => Err(format!(
            "refused:inference-ensure:unknown:{detail}\n  \
             why: podman did not say whether {INFERENCE_CONTAINER} exists, so ensure can \
             neither reuse nor create it, and an ok: here would be a silent degrade.\n  \
             remedy: run `podman inspect {INFERENCE_CONTAINER}` and fix what it reports \
             (podman socket/machine up, storage readable), then re-run \
             `tillandsias --ensure-enclave`."
        )),
        InferenceState::Absent => {
            eprintln!("[tillandsias] {INFERENCE_CONTAINER} is absent; creating it as {want_image}");
            create()?;
            Ok("created")
        }
        InferenceState::NotRunning { .. } | InferenceState::OldVersion { .. } => {
            eprintln!(
                "[tillandsias] {INFERENCE_CONTAINER} is {} ({state:?}); recreating it as {want_image}",
                state.token()
            );
            if !removed {
                return Err(format!(
                    "refused:inference-ensure:remove-failed:{}\n  \
                     why: {INFERENCE_CONTAINER} is {} and podman did not remove it, so a recreate \
                     would reuse the stale container.\n  \
                     remedy: read `podman inspect {INFERENCE_CONTAINER}` and `podman logs \
                     {INFERENCE_CONTAINER}`, remove it with `podman rm --force {INFERENCE_CONTAINER}`, \
                     then re-run `tillandsias --ensure-enclave`.",
                    state.token(),
                    state.token()
                ));
            }
            create()?;
            Ok("recreated")
        }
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
        assert_eq!(classify("", WANT).token(), "unknown");
        assert_eq!(classify("garbage", WANT).token(), "unknown");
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
            } else if inspect == "image-only" {
                // Real podman with the IMAGE present and no container: an
                // untyped inspect finds the image, whose object has no .State.
                "echo 'Error: template: inspect:1:19: executing \"inspect\" at <.State.Status>: can'\\''t evaluate field State in type interface {}' >&2; exit 125".to_string()
            } else if inspect == "error" {
                "echo 'Error: cannot connect to Podman socket' >&2; exit 125".to_string()
            } else {
                format!("printf '%s\\n' '{inspect}'")
            };
            std::fs::write(
                &bin,
                format!(
                    "#!/bin/sh\nprintf '%s\\n' \"$*\" >> '{}'\ncase \"$1\" in\n  container) if [ '{inspect}' = image-only ]; then echo 'Error: no such container \"tillandsias-inference\"' >&2; exit 125; fi; shift; {answer} ;;\n  inspect) {answer} ;;\n  rm) exit 0 ;;\nesac\nexit 0\n",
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

    // ---- litmus:ensure-enclave-missing-inference-creates (2975-gvgd) ----

    fn ensure_recording(fake_inspect: &str) -> (Result<&'static str, String>, bool, String) {
        let fake = FakePodman::new(fake_inspect);
        let mut created = false;
        let r = ensure_with(WANT, || {
            created = true;
            Ok(())
        });
        (r, created, fake.calls())
    }

    // A host that has the inference IMAGE but no container yet (fresh --init,
    // or the container was removed) must read as absent and create it.
    // An untyped `podman inspect` matched the image and refused as unknown.
    #[test]
    fn ensure_with_only_the_image_present_creates_the_container() {
        let _seam = crate::runtime_assets::podman_seam_lock();
        let _env = crate::runtime_assets::env_lock();
        let (r, created, calls) = ensure_recording("image-only");
        assert_eq!(r, Ok("created"), "calls: {calls}");
        assert!(created, "{calls}");
    }

    #[test]
    fn ensure_missing_inference_creates_it() {
        let _seam = crate::runtime_assets::podman_seam_lock();
        let _env = crate::runtime_assets::env_lock();
        let (r, created, calls) = ensure_recording("absent");
        assert_eq!(
            r,
            Ok("created"),
            "absent must print ok:inference-ensured:created"
        );
        assert!(created, "absent must run the create path");
        assert!(!calls.lines().any(|l| l.starts_with("rm ")), "{calls}");
    }

    #[test]
    fn ensure_unknown_podman_error_is_refused_never_ok() {
        let _seam = crate::runtime_assets::podman_seam_lock();
        let _env = crate::runtime_assets::env_lock();
        let (r, created, _) = ensure_recording("error");
        let err = r.expect_err("an unknown podman error must refuse, never ok");
        assert!(
            err.starts_with("refused:inference-ensure:unknown:")
                && err.contains("cannot connect to Podman socket")
                && err.contains("remedy:"),
            "{err}"
        );
        assert!(
            !err.lines().any(|l| l.trim_start().starts_with("ok:")),
            "{err}"
        );
        assert!(!created, "an unknown state must never create");
    }

    #[test]
    fn ensure_running_current_is_unchanged() {
        let _seam = crate::runtime_assets::podman_seam_lock();
        let _env = crate::runtime_assets::env_lock();
        let (r, created, calls) =
            ensure_recording("running|localhost/tillandsias-inference:v0.5.1.2");
        assert_eq!(r, Ok("current"));
        assert!(!created);
        assert!(!calls.lines().any(|l| l.starts_with("rm ")), "{calls}");
    }

    #[test]
    fn remote_no_container_wording_is_absent() {
        assert!(says_absent(
            "Error: no container with name or ID \"tillandsias-inference\" found"
        ));
        assert!(!says_absent("Error: cannot connect to Podman socket"));
    }
}
