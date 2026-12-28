// @trace order:2284-p6is
//! What an imagegen container does when podman cannot attach the CDI GPU.
//!
//! MEASURED on lenovinha (driver 620.70.06, 2026-11-24): `--device
//! nvidia.com/gpu=all` with any keep-id mapping exits 126 (`crun: mount_setattr
//! ... Operation not permitted`); without the mapping it starts. 2283-u8m6 fixed
//! inference. Three lanes share the flags: the studio and CorridorKey need the
//! NVIDIA card, and the sd.cpp engine can use another GPU. None renders on the
//! CPU (3097-amdi).

pub const CDI_GPU: &str = "nvidia.com/gpu=all";

pub fn carries_cdi(argv: &[String]) -> bool {
    argv.iter().any(|a| a == CDI_GPU)
}

#[cfg(any(test, feature = "host-services"))]
/// `argv` without `--device nvidia.com/gpu=all`, with `--device <instead>` in
/// its place when given.
pub fn without_cdi(argv: &[String], instead: Option<&str>) -> Vec<String> {
    let mut out: Vec<String> = Vec::with_capacity(argv.len());
    let mut i = 0;
    while i < argv.len() {
        if argv[i] == "--device" && argv.get(i + 1).is_some_and(|d| d == CDI_GPU) {
            if let Some(d) = instead {
                out.extend(["--device".to_string(), d.to_string()]);
            }
            i += 2;
        } else {
            out.push(argv[i].clone());
            i += 1;
        }
    }
    out
}

/// podman's own exit codes for a container that never ran: 125 (podman) and 126
/// (the runtime could not start it). An engine that ran and failed is neither,
/// and a render must not be repeated because of it.
#[cfg(any(test, feature = "host-services"))]
pub fn never_started(code: Option<i32>) -> bool {
    matches!(code, Some(125 | 126))
}

/// The sd.cpp engine's second device: the render nodes, as `sandbox_args` picks
/// on a host with no CDI spec; none where there are none, and then no retry.
#[cfg(feature = "host-services")]
pub fn engine_second_device() -> Option<&'static str> {
    has_render_node(std::path::Path::new("/dev/dri")).then_some("/dev/dri")
}

/// A display-only `/dev/dri` (card0, no renderD*) cannot render an image.
#[cfg(feature = "host-services")]
fn has_render_node(dri: &std::path::Path) -> bool {
    std::fs::read_dir(dri).is_ok_and(|d| {
        d.flatten()
            .any(|e| e.file_name().to_string_lossy().starts_with("renderD"))
    })
}

/// The NVIDIA card could not be attached and there is no other GPU.
#[cfg(feature = "host-services")]
pub fn engine_no_second_gpu(cause: &str) -> String {
    gpu_required(
        "the image engine",
        &format!(
            "podman could not attach the NVIDIA GPU ({}) and this host has no other",
            cause.trim()
        ),
        "Repair the GPU access of containers, or use another computer with a GPU.",
    )
}

#[cfg(any(test, feature = "host-services"))]
pub fn notice(what: &str, cause: &str, now: &str) {
    eprintln!(
        "[tillandsias] {what} could not start with the GPU ({}); {now}",
        cause.trim()
    );
}

#[cfg(any(test, feature = "host-services"))]
/// A failed retry names both causes.
pub fn both(second: String, first: &str) -> String {
    format!("{second}\n(first attempt, with the GPU: {})", first.trim())
}

/// ORDER 3097-amdi (operator ruling 2026-12-27): images are rendered only on a
/// GPU. A host without a usable one refuses at once, before anything is built,
/// downloaded or started. `why` says what is missing, `instead` what to do.
pub fn gpu_required(what: &str, why: &str, instead: &str) -> String {
    format!(
        "gpu_required: {what} runs only on a GPU, and {why}. Nothing was started. \
         Rendering on the CPU takes too long to be useful, so it is refused. {instead}"
    )
}

/// The studio's one start, with the card. podman failing to attach it is
/// reported with its cause and never retried on the CPU (3097-amdi).
pub async fn start_studio<R, F>(with: Vec<String>, tag: &str, run: R) -> Result<(), String>
where
    R: FnOnce(Vec<String>) -> F,
    F: std::future::Future<Output = Result<String, String>>,
{
    if !carries_cdi(&with) {
        return Err(crate::imagegen_studio::no_gpu_refusal());
    }
    let mut argv = with;
    argv.push(tag.to_string());
    run(argv).await.map(|_| ()).map_err(|err| {
        format!(
            "the studio could not start with the GPU, and it is not retried on the CPU: {}",
            err.trim()
        )
    })
}

/// CorridorKey has no CPU path: the same start failure, refused by name.
#[cfg(feature = "host-services")]
pub fn corridorkey_refusal(code: Option<i32>, stderr: &str) -> Option<String> {
    // 125 also covers a missing image or a name clash; only the runtime's
    // refusal of the container is called a GPU failure.
    if code != Some(126) {
        return None;
    }
    let cause = stderr.lines().map(str::trim).rfind(|l| !l.is_empty());
    Some(format!(
        "corridorkey_gpu_unavailable: podman could not start the container with the NVIDIA GPU ({}); \
         CorridorKey runs only on the GPU, so it is not retried on CPU",
        cause.unwrap_or("no message")
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

    fn v(a: &[&str]) -> Vec<String> {
        a.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn the_cdi_device_is_removed_or_replaced_and_nothing_else_moves() {
        let a = v(&["--userns=keep-id", "--device", CDI_GPU, "--mount", "x"]);
        assert_eq!(
            without_cdi(&a, None),
            v(&["--userns=keep-id", "--mount", "x"])
        );
        assert_eq!(
            without_cdi(&a, Some("/dev/dri")),
            v(&["--userns=keep-id", "--device", "/dev/dri", "--mount", "x"])
        );
        let dri = v(&["--device", "/dev/dri", "img"]);
        assert_eq!(without_cdi(&dri, None), dri);
    }

    async fn drive(
        args: &[&str],
        answer: Result<String, String>,
    ) -> (Result<(), String>, Vec<Vec<String>>) {
        let seen = RefCell::new(Vec::new());
        let r = start_studio(v(args), "img", |a| {
            seen.borrow_mut().push(a);
            async move { answer }
        })
        .await;
        (r, seen.into_inner())
    }

    /// 3097-amdi. Pre-fix: FAILS, a failed attach ran again with `--cpu`, and a
    /// start without a card began with `--cpu`.
    #[tokio::test]
    async fn the_studio_never_runs_on_the_cpu() {
        let gpu = ["--device", CDI_GPU];
        let (r, seen) = drive(&gpu, Ok("id".into())).await;
        assert!(r.is_ok());
        assert_eq!(seen, vec![v(&["--device", CDI_GPU, "img"])]);

        let (r, seen) = drive(&gpu, Err("stderr: crun: mount_setattr".into())).await;
        let e = r.unwrap_err();
        assert!(
            e.contains("mount_setattr") && e.contains("not retried on the CPU"),
            "{e}"
        );
        assert_eq!(seen.len(), 1, "one start, no retry");

        let (r, seen) = drive(&["-d"], Ok("id".into())).await;
        let e = r.unwrap_err();
        assert!(e.starts_with("gpu_required:"), "{e}");
        assert!(seen.is_empty(), "podman is never asked: {seen:?}");
    }

    #[test]
    fn only_a_container_that_never_ran_is_retried() {
        assert!(never_started(Some(125)) && never_started(Some(126)));
        for ran in [Some(0), Some(1), Some(127), Some(137), Some(139), None] {
            assert!(!never_started(ran), "{ran:?}");
        }
    }

    #[cfg(feature = "host-services")]
    #[test]
    fn corridorkey_names_a_runtime_refusal_and_nothing_else() {
        let e = corridorkey_refusal(Some(126), "x\nError: crun: mount_setattr\n\n").unwrap();
        assert!(
            e.starts_with("corridorkey_gpu_unavailable:") && e.contains("mount_setattr"),
            "{e}"
        );
        assert!(corridorkey_refusal(Some(1), "CUDA out of memory").is_none());
        assert!(corridorkey_refusal(Some(125), "image not known").is_none());
        assert!(corridorkey_refusal(None, "").is_none());
    }
}
